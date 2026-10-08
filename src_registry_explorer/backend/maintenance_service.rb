require_relative 'support'

module RegistryExplorer
  class MaintenanceService
    def initialize(runtime)
      @runtime, @storage = runtime, runtime.storage
    end

    def clean_tags(items, conditions)
      policy = retention_policy(conditions)
      selected = validate_tags(items)
      mutate(:retention) do |snapshot, warnings|
        detach(snapshot, retention_removals(snapshot, selected, *policy), warnings: warnings)
      end
    end

    def clean_registry(conditions)
      policy = retention_policy(conditions)
      mutate(:automatic_cleanup) do |snapshot, warnings|
        selected = snapshot.scan[:repositories].flat_map do |repo, data|
          data[:tags].keys.map { |tag| [repo, tag] }
        end
        removals = retention_removals(snapshot, selected, *policy)
        protected = surviving_blobs(snapshot, removals, warnings: warnings)
        retained = detach(snapshot, removals, protected: protected)
        # The exclusive lock keeps this inventory valid across retention and the sweep.
        requested = snapshot.scan[:inventory].keys.to_set - protected
        collected = sweep(snapshot, requested, protected)
        retained.merge(collected) { |_, first, second| first + second }.merge(tags_examined: selected.size)
      end
    end

    def delete_images(items, soft: true)
      raise InvalidInput, 'Image selection must be an array' unless items.is_a?(Array)
      selected = items.map do |repo, tag, sha|
        [@storage.repository(repo), @storage.tag_name(tag), @storage.digest(sha)]
      end.uniq
      mutate(:delete_images) do |snapshot, warnings|
        removals, deleted_tags = {}, Set.new
        selected.each do |repo, name, sha|
          info = snapshot.scan[:repositories].fetch(repo)[:tags].fetch(name)
          raise InvalidInput, 'Image is not part of the selected tag' unless info[:indexes].include?(sha) || info[:current] == sha
          raise UnsafeOperation, "Current image of tag can't be deleted in SOFT mode" if soft && info[:current] == sha
          (removals[[repo, name]] ||= Set.new) << sha
          deleted_tags << [repo, name] if !soft && info[:current] == sha
        end
        protected = surviving_blobs(snapshot, removals, deleted_tags, warnings: warnings)
        if !soft
          raise UnsafeOperation, 'Registry API is not configured' unless @runtime.client
          selected.each do |_, _, sha|
            raise UnsafeOperation, "Digest #{sha} is required by another retained tag or image" if protected.include?(sha)
          end
          selected.map { |repo, _, sha| [repo, sha] }.uniq.each do |repo, sha|
            delete_manifest(repo, sha, snapshot.graph.node(sha).node_type)
          end
        end
        detach(snapshot, removals, deleted_tags: deleted_tags, protected: protected)
      end
    end

    def delete_tags(items, soft: true)
      selected = validate_tags(items)
      mutate(:delete_tags) do |snapshot, warnings|
        removals = selected.to_h do |repo, name|
          info = snapshot.scan[:repositories].fetch(repo)[:tags].fetch(name)
          [[repo, name], info[:indexes] | Set[info[:current]]]
        end
        deleted_tags = selected.to_set
        protected = surviving_blobs(snapshot, removals, deleted_tags, warnings: warnings)
        unless soft
          raise UnsafeOperation, 'Registry API is not configured' unless @runtime.client
          selected.each do |repo, name|
            sha = snapshot.scan[:repositories][repo][:tags][name][:current]
            raise UnsafeOperation, "Digest #{sha} is required by another retained tag or image" if protected.include?(sha)
          end
          selected.map { |repo, name| [repo, snapshot.scan[:repositories][repo][:tags][name][:current]] }.uniq.each do |repo, sha|
            delete_manifest(repo, sha, snapshot.graph.node(sha).node_type)
          end
        end
        detach(snapshot, removals, deleted_tags: deleted_tags, protected: protected)
      end
    end

    def collect(candidates, discard_history: false)
      raise InvalidInput, 'GC candidates must be an array of SHA-256 digests' unless candidates.is_a?(Array)
      requested = candidates.map { |sha| @storage.digest(sha) }.to_set
      mutate(:garbage_collection) do |snapshot, warnings|
        protected = snapshot.protected_blobs(discard_history: discard_history, warnings: warnings)
        sweep(snapshot, requested, protected)
      end
    end

    def retag(repo, old_tag, new_tag, sha)
      repo, old_tag, new_tag, sha = @storage.repository(repo), @storage.tag_name(old_tag), @storage.tag_name(new_tag), @storage.digest(sha)
      mutate(:retag) do |snapshot|
        info = snapshot.scan[:repositories].fetch(repo)[:tags].fetch(old_tag)
        raise InvalidInput, 'Image does not belong to the source tag' unless info[:current] == sha || info[:linked].include?(sha)
        snapshot.graph.required(Set[sha], strict: true)
        raise UnsafeOperation, 'Registry API is not configured' unless @runtime.client
        path = @storage.safe_path(@storage.blob_path(sha))
        @runtime.client.put_manifest(repo, new_tag, File.binread(path), snapshot.graph.node(sha).node_type)
        {tags: 1}
      end
    end

    private

    def retention_policy(conditions)
      raise InvalidInput, 'Retention conditions must be an object' unless conditions.is_a?(Hash) && !conditions.empty?
      count = conditions[:at_least_to_retain_number]
      raise InvalidInput, 'Retention count must be a non-negative integer' if count && (!count.is_a?(Integer) || count.negative?)
      deadline = conditions[:deadline_to_retain]
      raise InvalidInput, 'Retention deadline must be a string' if deadline && !deadline.is_a?(String)
      deadline = deadline && !deadline.empty? ? Time.parse(deadline) : nil
      raise InvalidInput, 'Provide a retention count or non-empty deadline' if count.nil? && deadline.nil?
      [count, deadline]
    rescue ArgumentError
      raise InvalidInput, 'Invalid retention deadline or image creation date'
    end

    def retention_removals(snapshot, selected, count, deadline)
      selected.to_h do |repo, name|
        tag = snapshot.tag(repo, name)
        retained = Set[tag[:current_index_sha256]]
        history = tag[:index_Nodes].reject { |entry| retained.include?(entry[:node].sha256) }
        dated, unknown = history.partition { |entry| entry[:node].created_at }
        dated = dated.sort_by { |entry| Time.parse(entry[:node].created_at) }.reverse
        dated.first([count.to_i - 1, 0].max).each { |entry| retained << entry[:node].sha256 } if count
        dated.each { |entry| retained << entry[:node].sha256 if deadline && Time.parse(entry[:node].created_at) >= deadline }
        unknown.each { |entry| retained << entry[:node].sha256 }
        [[repo, name], history.map { |entry| entry[:node].sha256 }.to_set - retained]
      end
    rescue ArgumentError
      raise InvalidInput, 'Invalid retention deadline or image creation date'
    end

    def sweep(snapshot, requested, protected)
      eligible = (requested & snapshot.scan[:inventory].keys.to_set) - protected
      counts = {blobs: 0, layers: 0, revisions: 0, indexes: 0, skipped: (requested - eligible).size,
                candidates: requested.size, protected: protected.size}
      return counts if requested.empty?
      snapshot.scan[:repositories].each do |name, repo|
        (repo[:layers] & eligible).each do |sha|
          counts[:layers] += remove(File.join(repo[:path], '_layers/sha256', sha))
        end
        (repo[:revisions] & eligible).each { |sha| counts[:revisions] += remove(@storage.revision_path(name, sha)) }
        repo[:tags].each do |tag, info|
          info[:indexes].each do |sha|
            next if sha == info[:current]
            next unless eligible.include?(sha) || (!repo[:linked].include?(sha) && !protected.include?(sha))
            counts[:indexes] += remove(File.join(@storage.tag_path(name, tag), 'index/sha256', sha))
          end
        end
      end
      eligible.each { |sha| counts[:blobs] += remove(File.dirname(@storage.blob_path(sha))) }
      verify_protected(protected)
      counts
    end

    def validate_tags(items)
      raise InvalidInput, 'Tag selection must be an array' unless items.is_a?(Array)
      items.map { |repo, tag| [@storage.repository(repo), @storage.tag_name(tag)] }.uniq
    end

    def mutate(phase)
      previous = Fiber[:registry_maintenance_progress]
      raise ReadOnlyError, 'Registry explorer is in read-only mode' if @runtime.read_only
      stats = {removed_entries: 0}
      warnings = {}
      Fiber[:registry_maintenance_progress] = stats
      result = RegistryExplorer.measure(stats, phase) do
        @storage.with_lock(write: true) do
          begin
            yield @runtime.manager.build, warnings
          ensure
            @runtime.manager.invalidate
          end
        end
      end
      result = result.merge(attestation_warnings: warnings.size) unless warnings.empty?
      RegistryExplorer.log('Registry maintenance completed', stats.merge(result))
      result
    rescue KeyError
      raise InvalidInput, 'Selected repository or tag does not exist'
    rescue StandardError => e
      RegistryExplorer.log('Registry maintenance failed', (stats || {}).merge(operation: phase, error: e.message), level: :error)
      raise
    ensure
      Fiber[:registry_maintenance_progress] = previous
    end

    def surviving_blobs(snapshot, removals, deleted_tags = Set.new, warnings: nil)
      raise UnsafeOperation, 'Registry metadata contains invalid or missing links; repair them before maintenance' unless snapshot.scan[:errors].empty?
      roots = Set.new
      snapshot.scan[:repositories].each do |repo, data|
        data[:tags].each do |tag, info|
          next if deleted_tags.include?([repo, tag])
          roots << info[:current]
          roots.merge(info[:linked] - removals.fetch([repo, tag], Set.new))
        end
      end
      linked = snapshot.scan[:repositories].values.reduce(Set.new) { |set, repo| set | repo[:linked] }
      snapshot.graph.protect(roots, linked, warnings: warnings)
    end

    def detach(snapshot, removals, deleted_tags: Set.new, protected: nil, warnings: nil)
      protected ||= surviving_blobs(snapshot, removals, deleted_tags, warnings: warnings)
      counts = {indexes: 0, revisions: 0, tags: 0}
      removals.each do |(repo, tag), digests|
        digests.each do |sha|
          counts[:indexes] += remove(File.join(@storage.tag_path(repo, tag), 'index/sha256', sha))
          counts[:revisions] += remove(@storage.revision_path(repo, sha)) unless protected.include?(sha)
        end
      end
      deleted_tags.each { |repo, tag| counts[:tags] += remove(@storage.tag_path(repo, tag)) }
      verify_protected(protected)
      counts
    end

    def verify_protected(digests)
      missing = digests.find { |sha| !@storage.blob_info(sha) }
      raise UnsafeOperation, "Retained blob #{missing} is missing after maintenance; verify registry data" if missing
    end

    def delete_manifest(repo, sha, type)
      progress = Fiber[:registry_maintenance_progress]
      progress[:registry_delete_attempts] = progress.fetch(:registry_delete_attempts, 0) + 1
      @runtime.client.delete_manifest(repo, sha, type)
      progress[:registry_deletes] = progress.fetch(:registry_deletes, 0) + 1
    end

    def remove(path)
      path = @storage.safe_path(path)
      return 0 unless File.exist?(path)
      FileUtils.remove_entry_secure(path)
      Fiber[:registry_maintenance_progress][:removed_entries] += 1
      1
    rescue SystemCallError => e
      count = Fiber[:registry_maintenance_progress]&.fetch(:removed_entries, 0) || 0
      raise UnsafeOperation, "Filesystem removal failed after #{count} entries were removed: #{e.message}"
    end
  end
end

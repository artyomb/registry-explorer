require_relative 'support'
require 'monitor'

module RegistryExplorer
  class Node
    attr_reader :node_type, :sha256, :node_size, :actual_blob_size, :links, :created_at, :created_by

    def initialize(type:, sha:, declared_size:, actual_size:, links:, problems:, included:, size:, created_at: nil, created_by: nil)
      @node_type, @sha256, @node_size, @actual_blob_size = type, sha, declared_size, actual_size
      @links, @problems, @included, @size = links.freeze, problems.freeze, included.freeze, size
      @created_at, @created_by = created_at, created_by
      freeze
    end

    def get_included_blobs = @included
    def get_problem_blobs = @problems
    def get_effective_size = @size

    def with_history(history)
      self.class.new(type: node_type, sha: sha256, declared_size: node_size, actual_size: actual_blob_size,
                     links: links, problems: @problems, included: @included, size: @size,
                     created_at: history[:created], created_by: history[:created_by])
    end
  end

  class ManifestGraph
    INDEX_TYPES = %w[application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json].freeze
    MANIFEST_TYPES = %w[application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json application/vnd.oci.artifact.manifest.v1+json].freeze
    ATTESTATION_TYPE = 'application/vnd.docker.attestation.manifest.v1+json'.freeze
    IN_TOTO_TYPE = 'application/vnd.in-toto+json'.freeze
    attr_reader :inventory, :records, :referrers

    def initialize(storage, blobs, scan, stats)
      @storage, @blobs, @inventory, @stats = storage, blobs, scan[:inventory], stats
      @monitor = Monitor.new
      @records, @nodes, @metadata, @referrers = {}, {true => {}, false => {}}, {}, Hash.new { |h, k| h[k] = Set.new }
      roots = scan[:repositories].values.flat_map do |repo|
        repo[:revisions].to_a + repo[:tags].values.flat_map { |tag| tag[:indexes].to_a + [tag[:current]].compact }
      end
      RegistryExplorer.measure(stats, :graph_load) { roots.uniq.each { |sha| record(sha) } }
      @blobs.prune(inventory)
    end

    def record(sha, type = nil, depth = 0)
      @monitor.synchronize { load_record(sha, type, depth) }
    end

    def load_record(sha, type, depth)
      return @records[sha] if @records.key?(sha)
      unless inventory.key?(sha) || inventory.frozen?
        info = @storage.blob_info(sha)
        inventory[sha] = info if info
      end
      result = {sha: sha, type: type, descriptors: [], problem: !inventory[sha]}
      @records[sha] = result
      if !result[:problem] && (type.nil? || type.include?('json'))
        begin
          raise InvalidInput, 'Manifest graph exceeds the depth limit' if depth > 256
          json = @blobs.json(sha, inventory, @stats)
          result[:json] = json
          type ||= json[:mediaType]
          type ||= 'application/vnd.docker.distribution.manifest.v2+json' if json[:config] && json[:layers]
          if (INDEX_TYPES + MANIFEST_TYPES).include?(json[:mediaType]) && type != json[:mediaType]
            raise InvalidInput, 'Descriptor media type does not match manifest content'
          end
          result[:type], result[:json] = type, json
          # Remember the subject even if a referrer's remaining descriptors are broken.
          if (INDEX_TYPES + MANIFEST_TYPES).include?(type) && json[:subject].is_a?(Hash) && json[:subject][:digest]
            subject = json[:subject][:digest].delete_prefix('sha256:')
            @storage.digest(subject)
            @referrers[subject] << sha
          end
          result[:descriptors] = descriptors(json, type)
          validate_config(json) if type.to_s.include?('config') || type == 'application/vnd.docker.container.image.v1+json'
          result[:descriptors].each do |edge|
            @storage.digest(edge[:sha])
            record(edge[:sha], edge[:type], depth + 1) unless edge[:external] && !inventory.key?(edge[:sha])
          end
        rescue StandardError => e
          result[:problem], result[:error] = true, e.message
        end
      end
      RegistryExplorer.freeze_data(result)
    end

    def node(sha, attestations: true, visiting: Set.new, declared_size: nil, type: nil, external: false)
      @monitor.synchronize do
        build_node(sha, attestations: attestations, visiting: visiting, declared_size: declared_size, type: type, external: external)
      end
    end

    def build_node(sha, attestations:, visiting:, declared_size:, type:, external:)
      @storage.digest(sha)
      return make_node(sha, type, declared_size, [], Set.new, Set.new) if external && !inventory.key?(sha)
      cached = @nodes[attestations][sha]
      return cached if cached
      if visiting.include?(sha) || visiting.size > 256
        return make_node(sha, type, declared_size, [], Set[sha], Set[sha])
      end
      info = record(sha, type)
      visiting.add(sha)
      edges = info[:descriptors]
      edges = [] if info[:problem]
      # Preserve the existing hidden-attestation view without mutating source JSON.
      edges = [] if !attestations && edges.any? { |edge| edge[:type].to_s.include?('in-toto') }
      history = !info[:problem] && info.dig(:json, :config).is_a?(Hash) ? configuration_history(info) : []
      links = edges.map do |edge|
        child = node(edge[:sha], attestations: attestations, visiting: visiting, declared_size: edge[:size],
                     type: edge[:type], external: edge[:external])
        if edge[:path].first == :layers
          child = child.with_history(history[edge[:layer_index]] || {}) unless history.empty?
        end
        {path: edge[:path], node: child}.freeze
      end
      visiting.delete(sha)
      problems = info[:problem] && !external ? Set[sha] : Set.new
      included = external && !inventory.key?(sha) ? Set.new : Set[sha]
      links.each do |link|
        problems.merge(link[:node].get_problem_blobs)
        included.merge(link[:node].get_included_blobs)
      end
      @nodes[attestations][sha] = make_node(sha, info[:type], declared_size, links, problems, included,
                                          created_at: metadata(sha)&.dig(:created_at))
    end

    def metadata(sha, visiting = Set.new)
      @monitor.synchronize { read_metadata(sha, visiting) }
    end

    def read_metadata(sha, visiting)
      return @metadata[sha] if @metadata.key?(sha)
      return nil if visiting.include?(sha) || visiting.size > 256
      visiting.add(sha)
      info = record(sha)
      json = info[:problem] ? nil : info[:json]
      result = nil
      if json && json[:manifests]
        image = json[:manifests].find do |desc|
          child = record(desc[:digest].delete_prefix('sha256:'), desc[:mediaType])
          !child[:descriptors].any? { |edge| edge[:type].to_s.include?('in-toto') }
        end
        result = metadata(image[:digest].delete_prefix('sha256:'), visiting) if image
      elsif json && json[:config] && json[:config][:digest]
        config_record = record(json[:config][:digest].delete_prefix('sha256:'), json[:config][:mediaType])
        config = config_record[:problem] ? nil : config_record[:json]
        if config
          options = config[:config] || {}
          result = {created_at: config[:created], os: config[:os], architecture: config[:architecture],
                    environment: options[:Env], labels: options[:Labels], entrypoint: options[:Entrypoint], cmd: options[:Cmd]}
          env = Array(options[:Env]).filter_map do |value|
            key, content = value.split('=', 2)
            [key.to_sym, content] if content
          end.to_h
          result[:gitlab_ci_cd_env] = env.select { |key, _| key.to_s.include?('GITLAB') } if env.keys.any? { |key| key.to_s.include?('GITLAB') }
          result[:github_ci_cd_env] = env.select { |key, _| key.to_s.include?('GITHUB') } if env.keys.any? { |key| key.to_s.include?('GITHUB') }
          RegistryExplorer.freeze_data(result)
        end
      end
      visiting.delete(sha)
      @metadata[sha] = result
    end

    def required(roots, strict: false)
      result = Set.new
      Array(roots.to_a).each do |sha|
        entry = node(sha)
        if strict && (!entry.get_problem_blobs.empty? || !(INDEX_TYPES + MANIFEST_TYPES).include?(entry.node_type))
          raise UnsafeOperation, "Cannot safely traverse retained manifest #{sha}"
        end
        result.merge(entry.get_included_blobs)
      end
      result
    end

    def protect(roots, linked_revisions, strict: true, warnings: nil)
      state = {required: Set.new, visited: Set.new, visiting: Set.new, warnings: {}}
      roots.each { |sha| protect_root(sha, state, strict) }
      checked_referrers = Set.new
      loop do
        artifacts = state[:required].flat_map { |sha| @referrers.fetch(sha, Set.new).to_a }.to_set & linked_revisions
        added = artifacts - checked_referrers
        break if added.empty?
        checked_referrers.merge(added)
        added.each { |sha| protect_root(sha, state, strict) }
      end
      unless state[:warnings].empty?
        warnings&.merge!(state[:warnings])
        RegistryExplorer.log('Registry maintenance proceeding with incomplete attestation metadata',
                             {attestation_warnings: state[:warnings].size, sample_problems: state[:warnings].each_value.take(10)}, level: :warn)
      end
      # Missing optional metadata cannot be checked for presence after the sweep.
      state[:required].select { |sha| inventory.key?(sha) }.to_set
    end

    private

    private :load_record, :build_node, :read_metadata

    def protect_root(sha, state, strict)
      entry = node(sha)
      if (INDEX_TYPES + MANIFEST_TYPES).include?(entry.node_type) && entry.get_problem_blobs.empty?
        state[:required].merge(entry.get_included_blobs)
      else
        protect_entry({sha: sha, manifest: true}, sha, state, strict)
      end
    end

    def protect_entry(edge, root, state, strict, optional: false)
      sha = @storage.digest(edge[:sha])
      return if edge[:external] && !inventory.key?(sha)
      info = record(sha, edge[:type])
      optional ||= edge[:manifest] && (edge[:attestation] || attestation_manifest?(info))
      # The same digest may be optional here but required by a runnable image elsewhere.
      key = [sha, !!optional, !!edge[:manifest]]
      return if state[:visited].include?(key)
      state[:required] << sha
      cycle = state[:visiting].include?(key) || state[:visiting].size > 256
      unsupported = edge[:manifest] && !(INDEX_TYPES + MANIFEST_TYPES).include?(info[:type])
      if info[:problem] || unsupported || cycle
        reason = info[:error] || (cycle ? 'Manifest graph contains a cycle or exceeds the depth limit' : 'Referenced blob is missing or unsupported')
        raise UnsafeOperation, "Cannot safely traverse retained manifest #{root}: #{sha} (#{reason})" if strict && !optional
        state[:warnings][sha] = {sha256: sha, retained_manifest: root, error: reason} if optional
        return if cycle
      end
      state[:visiting] << key
      begin
        edges = info[:problem] ? (optional ? known_attestation_edges(info) : []) : info[:descriptors]
        edges.each do |child|
          metadata = optional && (child[:path].first == :config ||
                                  (%i[layers blobs].include?(child[:path].first) && child[:type] == IN_TOTO_TYPE))
          protect_entry(child, root, state, strict, optional: metadata)
        end
        state[:visited] << key
      ensure
        state[:visiting].delete(key)
      end
    end

    def attestation_manifest?(info)
      return false unless MANIFEST_TYPES.include?(info[:type]) && info[:json].is_a?(Hash)
      json = info[:json]
      return true if json[:artifactType] == ATTESTATION_TYPE
      return false if json[:artifactType]
      layers = json[:layers]
      layers.is_a?(Array) && !layers.empty? && layers.all? { |layer| layer.is_a?(Hash) && layer[:mediaType] == IN_TOTO_TYPE }
    end

    def known_attestation_edges(info)
      json = info[:json]
      return [] unless json.is_a?(Hash)
      %i[config layers blobs manifests subject].flat_map do |key|
        values = json[key].is_a?(Array) ? json[key] : [json[key]].compact
        values.each_with_index.filter_map do |desc, index|
          next unless desc.is_a?(Hash) && desc[:digest].is_a?(String) && desc[:digest].match?(/\Asha256:[a-f0-9]{64}\z/)
          edge = descriptor_edge(desc, key, index, json[key].is_a?(Array))
          edge[:type] = nil unless edge[:type].is_a?(String)
          edge
        end
      end
    end

    def descriptor_edge(desc, key, index, array)
      annotations, platform = desc.values_at(:annotations, :platform)
      attestation = key == :manifests && annotations.is_a?(Hash) && platform.is_a?(Hash) &&
                    annotations[:'vnd.docker.reference.type'] == 'attestation-manifest' &&
                    platform[:os] == 'unknown' && platform[:architecture] == 'unknown'
      {sha: desc[:digest].delete_prefix('sha256:'), type: desc[:mediaType], size: desc[:size],
       path: array ? [key, "[#{index}]"] : [key], layer_index: index,
       manifest: %i[manifests subject].include?(key), attestation: attestation,
       external: !!(desc[:urls].is_a?(Array) && !desc[:urls].empty? && desc[:mediaType].to_s.match?(/foreign|nondistributable/))}
    end

    def descriptors(json, type)
      return [] if type.to_s.include?('in-toto') || type.to_s.include?('config')
      if INDEX_TYPES.include?(type)
        raise InvalidInput, 'Invalid manifest index' unless json[:schemaVersion] == 2 && json[:manifests].is_a?(Array)
      elsif MANIFEST_TYPES.include?(type) && type != 'application/vnd.oci.artifact.manifest.v1+json'
        raise InvalidInput, 'Invalid image manifest' unless json[:schemaVersion] == 2 && json[:config].is_a?(Hash) && json[:layers].is_a?(Array)
      elsif type == 'application/vnd.oci.artifact.manifest.v1+json'
        raise InvalidInput, 'Invalid artifact manifest' unless json[:blobs].is_a?(Array)
      end
      keys = if INDEX_TYPES.include?(type)
               [:manifests, :subject]
             elsif MANIFEST_TYPES.include?(type)
               [:config, :layers, :blobs, :subject]
             else
               raise InvalidInput, "Unsupported manifest type: #{type}" if json[:schemaVersion] || json[:digest] || json[:manifests] || json[:layers]
               []
             end
      keys.flat_map do |key|
        values = json[key].is_a?(Array) ? json[key] : [json[key]].compact
        values.each_with_index.map do |desc, index|
          raise InvalidInput, 'Invalid manifest descriptor' unless desc.is_a?(Hash) && desc[:digest].is_a?(String) && desc[:digest].start_with?('sha256:')
          raise InvalidInput, 'Invalid descriptor media type' if desc[:mediaType] && !desc[:mediaType].is_a?(String)
          if key == :manifests && desc[:mediaType] && !(INDEX_TYPES + MANIFEST_TYPES).include?(desc[:mediaType])
            raise InvalidInput, 'Unsupported index child media type'
          end
          descriptor_edge(desc, key, index, json[key].is_a?(Array))
        end
      end
    end

    def configuration_history(info)
      digest = info.dig(:json, :config, :digest)
      return [] unless digest
      entry = record(digest.delete_prefix('sha256:'))
      config = entry[:problem] ? nil : entry[:json]
      Array(config&.dig(:history)).reject { |entry| entry[:empty_layer] }
    end

    def validate_config(json)
      raise InvalidInput, 'Invalid image creation time' if json[:created] && !json[:created].is_a?(String)
      raise InvalidInput, 'Invalid image configuration' if json[:config] && !json[:config].is_a?(Hash)
      history = json[:history]
      raise InvalidInput, 'Invalid image history' if history && (!history.is_a?(Array) || !history.all? { |item| item.is_a?(Hash) })
      env = json.dig(:config, :Env)
      raise InvalidInput, 'Invalid image environment' if env && (!env.is_a?(Array) || !env.all? { |value| value.is_a?(String) })
    end

    def make_node(sha, type, declared, links, problems, included, created_at: nil)
      Node.new(type: type, sha: sha, declared_size: declared, actual_size: inventory.dig(sha, :size) || -1,
               links: links, problems: problems, included: included,
               size: included.sum { |digest| inventory.dig(digest, :size) || 0 }, created_at: created_at)
    end
  end
end

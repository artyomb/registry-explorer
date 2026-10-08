require 'find'
require_relative 'support'

module RegistryExplorer
  class FilesystemRegistry
    METADATA_DIRS = %w[_uploads _manifests _layers].freeze
    DIGEST = /\A[a-f0-9]{64}\z/
    TAG = /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/
    REPOSITORY = /\A[a-z0-9]+(?:[._-]+[a-z0-9]+)*(?:\/[a-z0-9]+(?:[._-]+[a-z0-9]+)*)*\z/

    attr_reader :root, :lock_path

    def initialize(root, lock_path: nil)
      @root = File.exist?(root) ? File.realpath(root) : File.expand_path(root)
      @lock_path = lock_path || File.join(@root, '.registry-explorer.lock')
    end

    def digest(value)
      raise InvalidInput, 'Invalid SHA-256 digest' unless value.is_a?(String) && DIGEST.match?(value)
      value
    end

    def repository(value)
      value = value.delete_prefix('/') if value.is_a?(String)
      raise InvalidInput, 'Invalid repository name' unless value.is_a?(String) && REPOSITORY.match?(value)
      value
    end

    def tag_name(value)
      raise InvalidInput, 'Invalid tag name' unless value.is_a?(String) && TAG.match?(value)
      value
    end

    def blob_path(value) = File.join(root, 'blobs/sha256', digest(value)[0, 2], value, 'data')
    def repository_path(value) = File.join(root, 'repositories', repository(value))
    def tag_path(repo, tag) = File.join(repository_path(repo), '_manifests/tags', tag_name(tag))
    def revision_path(repo, sha) = File.join(repository_path(repo), '_manifests/revisions/sha256', digest(sha))

    def safe_path(path)
      path = File.expand_path(path)
      raise InvalidInput, 'Path is outside registry storage' unless path.start_with?(root + '/')
      validation = Fiber[:registry_path_validation]
      checked = validation && validation[:storage].equal?(self) ? validation[:paths] : nil
      return path if checked&.include?(path)
      if checked&.include?(File.dirname(path))
        raise InvalidInput, 'Symbolic links are not allowed in registry storage' if File.symlink?(path)
        checked.add(path)
        return path
      end
      current = root
      path.delete_prefix(root + '/').split('/').each do |part|
        current = File.join(current, part)
        next if checked&.include?(current)
        raise InvalidInput, 'Symbolic links are not allowed in registry storage' if File.symlink?(current)
        checked&.add(current)
      end
      path
    end

    def with_lock(write: false)
      FileUtils.mkdir_p(File.dirname(@lock_path))
      File.open(@lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        mode = write ? File::LOCK_EX : File::LOCK_SH
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep 0.005 until file.flock(mode | File::LOCK_NB)
        wait_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        RegistryExplorer.log('Registry lock acquired', {write: write, wait_ms: wait_ms.round(2)}) if wait_ms > 50
        previous = Fiber[:registry_path_validation]
        Fiber[:registry_path_validation] = {storage: self, paths: Set[root]}
        begin
          yield
        ensure
          Fiber[:registry_path_validation] = previous
          file.flock(File::LOCK_UN)
        end
      end
    end

    def children(path)
      safe_path(path)
      Dir.children(path).sort
    rescue Errno::ENOENT, Errno::ENOTDIR
      []
    end

    def read_link(path, errors = nil)
      safe_path(path)
      content = File.read(path, 256).strip
      match = /\Asha256:([a-f0-9]{64})\z/.match(content)
      raise InvalidInput, "Invalid registry link: #{path.delete_prefix(root)}" unless match
      match[1]
    rescue Errno::ENOENT, InvalidInput => e
      raise unless errors
      errors << e.message
      nil
    end

    def scan(stats, previous: nil)
      errors = []
      repositories = RegistryExplorer.measure(stats, :metadata_scan) do
        repository_paths.map do |path|
          name = path.delete_prefix(File.join(root, 'repositories') + '/')
          repository(name)
          revisions_path = File.join(path, '_manifests/revisions/sha256')
          cached = previous && previous[:repositories][name]
          revisions = cached ? cached[:revisions].dup : digest_children(revisions_path)
          linked = cached ? cached[:linked].dup : revisions.select do |sha|
            link = File.join(revisions_path, sha, 'link')
            File.file?(link) && read_link(link, errors) == sha
          end.to_set
          checked_links = {}
          tags = children(File.join(path, '_manifests/tags')).filter_map do |tag|
            tag_name(tag)
            tag_path = File.join(path, '_manifests/tags', tag)
            next unless File.directory?(safe_path(tag_path))
            current = read_link(File.join(tag_path, 'current/link'), errors)
            indexes = digest_children(File.join(tag_path, 'index/sha256'))
            if cached
              indexes.each do |sha|
                next if checked_links.key?(sha)
                link = safe_path(File.join(revisions_path, sha, 'link'))
                checked_links[sha] = File.file?(link)
                checked_links[sha] ? linked.add(sha) : linked.delete(sha)
              end
              revisions.merge(indexes & linked)
            end
            [tag, {path: tag_path, current: current, indexes: indexes, linked: indexes & linked}]
          end.to_h
          [name, {path: path, tags: tags, revisions: revisions, linked: linked,
                  layers: cached ? cached[:layers] : digest_children(File.join(path, '_layers/sha256'))}]
        end.to_h
      end
      inventory = RegistryExplorer.measure(stats, :blob_inventory) do
        if previous
          stats[:blob_inventory_reused] = true
          next previous[:inventory].dup
        end
        children(File.join(root, 'blobs/sha256')).each_with_object({}) do |partition, blobs|
          raise InvalidInput, 'Invalid blob partition' unless /\A[a-f0-9]{2}\z/.match?(partition)
          base = File.join(root, 'blobs/sha256', partition)
          digest_children(base).each do |sha|
            raise InvalidInput, 'Invalid blob partition for digest' unless sha.start_with?(partition)
            info = blob_info(sha)
            blobs[sha] = info if info
          end
        end
      end
      stats[:repositories] = repositories.size
      stats[:tags] = repositories.values.sum { |repo| repo[:tags].size }
      stats[:stored_blobs] = inventory.size
      inventory_signature = previous ? previous[:inventory_signature] : Digest::SHA256.hexdigest(Marshal.dump(inventory))
      {repositories: repositories, inventory: inventory, inventory_signature: inventory_signature, errors: errors}
    end

    def blob_info(sha)
      path = blob_path(sha)
      safe_path(File.dirname(path))
      stat = File.lstat(path)
      raise InvalidInput, 'Symbolic links are not allowed in registry storage' if stat.symlink?
      return unless stat.file?
      {size: stat.size, modified: stat.mtime, fingerprint: [stat.dev, stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]}
    rescue Errno::ENOENT
      nil
    end

    def repository_paths
      base = File.join(root, 'repositories')
      return [] unless File.directory?(safe_path(base))
      result = []
      Find.find(base) do |path|
        safe_path(path)
        next unless File.directory?(path)
        Find.prune if METADATA_DIRS.include?(File.basename(path))
        result << path if File.directory?(File.join(path, '_manifests'))
      end
      result.sort
    end

    def digest_children(path)
      children(path).each_with_object(Set.new) do |sha, result|
        digest(sha)
        child = File.join(path, sha)
        stat = File.lstat(child)
        raise InvalidInput, 'Symbolic links are not allowed in registry storage' if stat.symlink?
        validation = Fiber[:registry_path_validation]
        validation[:paths].add(child) if validation && validation[:storage].equal?(self)
        result << sha if stat.directory?
      end
    end
  end
end

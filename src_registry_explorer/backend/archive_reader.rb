require 'minitar'
require 'zlib'
require_relative 'support'

module RegistryExplorer
  class ArchiveReader
    MAX_ENTRIES = 100_000
    MAX_MEMBER_BYTES = 16 * 1024 * 1024

    def initialize(storage)
      @storage, @cache, @mutex = storage, {}, Mutex.new
    end

    def structure(sha)
      @storage.with_lock do
        path = @storage.safe_path(@storage.blob_path(sha))
        stat = File.stat(path)
        fingerprint = [stat.ino, stat.size, stat.mtime, stat.ctime]
        entry = @mutex.synchronize { @cache[sha] }
        return entry[:structure] if entry && entry[:fingerprint] == fingerprint
        tree = {size: 0, is_dir: true}
        members = {}
        count = 0
        each_entry(path) do |member|
          count += 1
          raise InvalidInput, 'Archive has too many entries' if count > MAX_ENTRIES
          name = member_path(member.full_name)
          members[name] = {size: member.directory? ? 0 : member.size, is_dir: member.directory?, position: count} unless name.empty?
        end
        members.each do |name, attributes|
          parts = name.split('/')
          next if parts.empty?
          size = attributes[:size]
          current = tree
          parts.each_with_index do |part, index|
            leaf = index == parts.length - 1
            current[part] ||= {size: 0, is_dir: !leaf || attributes[:is_dir]}
            raise InvalidInput, 'Archive file conflicts with a directory' if !leaf && !current[part][:is_dir]
            current[part][:size] += size
            current = current[part]
          end
          tree[:size] += size
        end
        RegistryExplorer.freeze_data(tree)
        @mutex.synchronize do
          @cache.shift if @cache.size >= 16
          @cache[sha] = {fingerprint: fingerprint, structure: tree, positions: members.transform_values { |item| item[:position] }.freeze}
        end
        tree
      end
    end

    def content(sha, requested)
      requested = member_path(requested)
      @storage.with_lock do
        path = @storage.safe_path(@storage.blob_path(sha))
        stat = File.stat(path)
        fingerprint = [stat.ino, stat.size, stat.mtime, stat.ctime]
        cached = @mutex.synchronize { @cache[sha] }
        position = cached[:positions][requested] if cached && cached[:fingerprint] == fingerprint
        result = 'File not found'
        count = 0
        each_entry(path) do |member|
          count += 1
          raise InvalidInput, 'Archive has too many entries' if count > MAX_ENTRIES
          next if position && count != position
          next unless member_path(member.full_name) == requested
          unless member.file?
            result = 'File not found'
            break if position
            next
          end
          raise InvalidInput, 'Archive member exceeds preview size limit' if member.size > MAX_MEMBER_BYTES
          result = (member.read || '').force_encoding('UTF-8').encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
          break if position
        end
        result
      end
    end

    private

    def member_path(name)
      raise InvalidInput, 'Archive member path is missing' unless name.is_a?(String)
      raise InvalidInput, 'Unsafe archive member path' if name.start_with?('/') || name.include?("\0") || name.split('/').include?('..')
      name.split('/').reject { |part| part.empty? || part == '.' }.join('/')
    end

    def each_entry(path)
      File.open(path, 'rb') do |file|
        magic = file.read(4)
        file.rewind
        raise InvalidInput, 'Zstd archive previews are not supported' if magic == "\x28\xb5\x2f\xfd".b
        stream = magic&.start_with?("\x1f\x8b".b) ? Zlib::GzipReader.new(file) : file
        begin
          Minitar::Reader.open(stream) { |reader| reader.each { |entry| yield entry } }
        ensure
          stream.close unless stream.closed?
        end
      end
    rescue Minitar::Error, Zlib::Error => e
      raise InvalidInput, "Invalid archive: #{e.message}"
    end
  end
end

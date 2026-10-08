require_relative 'support'

module RegistryExplorer
  class BlobStore
    MAX_JSON_BYTES = 32 * 1024 * 1024

    def initialize(storage)
      @storage = storage
      @cache = {}
      @mutex = Mutex.new
    end

    def json(sha, inventory, stats)
      info = inventory[sha]
      raise Errno::ENOENT, 'Blob data is missing' unless info
      raise InvalidInput, 'JSON blob exceeds size limit' if info[:size] > MAX_JSON_BYTES
      entry = @mutex.synchronize { @cache[sha] }
      if entry && entry[:fingerprint] == info[:fingerprint]
        stats[:json_reused] += 1
        raise InvalidInput, entry[:error] if entry[:error]
        return entry[:content]
      end
      stats[:json_parsed] += 1
      begin
        data = File.binread(@storage.safe_path(@storage.blob_path(sha)), info[:size] + 1)
        raise InvalidInput, 'JSON blob exceeds size limit' if data.bytesize > MAX_JSON_BYTES
        raise InvalidInput, 'JSON blob digest does not match its content' unless Digest::SHA256.hexdigest(data) == sha
        content = JSON.parse(data, symbolize_names: true)
        raise InvalidInput, 'Expected a JSON object' unless content.is_a?(Hash)
        RegistryExplorer.freeze_data(content)
        entry = {fingerprint: info[:fingerprint], content: content}
      rescue JSON::ParserError, InvalidInput => e
        entry = {fingerprint: info[:fingerprint], error: e.message}
      end
      @mutex.synchronize { @cache[sha] = entry }
      raise InvalidInput, entry[:error] if entry[:error]
      entry[:content]
    end

    def prune(inventory)
      @mutex.synchronize { @cache.delete_if { |sha, _| !inventory.key?(sha) } }
    end
  end
end

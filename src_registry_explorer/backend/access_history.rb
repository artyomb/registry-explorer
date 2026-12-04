require 'sqlite3'
require 'monitor'
require 'ipaddr'
require 'uri'
require_relative 'support'
require_relative 'manifest_graph'

module RegistryExplorer
  class AccessHistory
    MAX_BODY = 1024 * 1024
    MAX_EVENTS = 1000
    MANIFEST_TYPES = (ManifestGraph::INDEX_TYPES + ManifestGraph::MANIFEST_TYPES +
                      %w[application/vnd.docker.distribution.manifest.v1+json application/vnd.docker.distribution.manifest.v1+prettyjws]).freeze

    class View
      attr_reader :status, :reason, :verified_at, :last_notification_at

      def initialize(status:, reason:, rows: [], verified_at: nil, last_notification_at: nil)
        @status, @reason, @verified_at, @last_notification_at = status, reason, verified_at, last_notification_at
        @digests, @global, @tags, @repositories, @prefixes = {}, {}, {}, {}, {}
        paths = {}
        rows.each do |repo, sha, tag, micros, ip, method, kind|
          record = {repository: repo, digest: sha, tag: tag.empty? ? nil : tag, at: micros,
                    ip: ip, method: method, kind: kind}
          latest(@digests, [repo, sha], record)
          latest(@global, sha, record)
          latest(@tags, [repo, tag], record) unless tag.empty?
          latest(@repositories, repo, record)
          paths[repo] ||= repo.split('/').each_with_object([]) { |part, list| list << [list.last, part].compact.join('/') }
          paths[repo].each { |prefix| latest(@prefixes, prefix, record) }
        end
        RegistryExplorer.freeze_data([@digests, @global, @tags, @repositories, @prefixes, @status, @reason, @verified_at, @last_notification_at])
        freeze
      end

      def digest(sha, repo: nil) = repo ? @digests[[repo.delete_prefix('/'), sha]] : @global[sha]
      def repository(repo, descendants: true) = (descendants ? @prefixes : @repositories)[repo.delete_prefix('/')]

      def tag(repo, name, current)
        [@tags[[repo.delete_prefix('/'), name]], digest(current, repo: repo)].compact.max_by { |entry| entry[:at] }
      end

      private

      def latest(index, key, record)
        previous = index[key]
        index[key] = record if !previous || previous[:at] < record[:at]
      end
    end

    attr_reader :token, :path

    def initialize(storage, token: nil, path: nil, unavailable_reason: nil, enabled: true)
      @storage, @token = storage, token.to_s.dup.freeze
      raise InvalidInput, 'REGISTRY_ACCESS_ENABLED must be true or false' unless [true, false].include?(enabled)
      @enabled = enabled
      raise InvalidInput, 'REGISTRY_ACCESS_TOKEN must contain 32 to 512 visible ASCII characters' unless @token.empty? || @token.match?(/\A[!-~]{32,512}\z/)
      @path = File.expand_path(path.to_s.empty? ? "#{storage.lock_path}.access.sqlite3" : path).freeze
      @unavailable_reason = unavailable_reason.to_s.empty? ? 'not_configured' : unavailable_reason.to_s[0, 300]
      @mutex = Monitor.new
      RegistryExplorer.log('Unauthenticated registry access notifications enabled', {warning: 'Restrict /registry-events to trusted senders'}, level: :warn) if enabled? && @token.empty?
    end

    def enabled? = @enabled

    def snapshot
      return View.new(status: 'unavailable', reason: @unavailable_reason) unless enabled?
      @mutex.synchronize do
        fingerprint = signature
        return @cached if @cached && fingerprint == @fingerprint
        @cached = database do |db|
          db.transaction(:deferred) do
            meta = db.execute('SELECT name, value FROM metadata').to_h
            View.new(status: meta['verified_at'] ? 'available' : 'unverified',
                     reason: delivery_reason(meta),
                     verified_at: meta['verified_at'], last_notification_at: meta['last_notification_at'],
                     rows: db.execute('SELECT repository, digest, tag, occurred_at, ip, method, kind FROM accesses'))
          end
        end
        @fingerprint = fingerprint
        @last_error = nil
        @cached
      end
    rescue SQLite3::Exception, SystemCallError, IOError, UnsafeOperation => e
      report_failure(e)
      View.new(status: 'unavailable', reason: 'storage_unavailable')
    end

    def receive(envelope, now: Time.now.utc)
      raise UnsafeOperation, 'Registry access collection is not configured' unless enabled?
      events = envelope.is_a?(Hash) && envelope['events']
      raise InvalidInput, 'Expected a registry notification envelope' unless events.is_a?(Array) && events.size <= MAX_EVENTS
      parsed = events.filter_map { |event| parse_event(event, now) }
      accesses = parsed.filter_map { |event| event[:access] }
      @mutex.synchronize do
        database do |db|
          db.transaction(:immediate) do
            accesses.each do |record|
              db.execute(<<~SQL, record.values_at(:repository, :digest, :tag, :at, :ip, :method, :kind))
                INSERT INTO accesses (repository, digest, tag, occurred_at, ip, method, kind) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(repository, digest, tag) DO UPDATE SET
                  occurred_at = excluded.occurred_at, ip = excluded.ip, method = excluded.method, kind = excluded.kind
                WHERE excluded.occurred_at > accesses.occurred_at
              SQL
            end
            stamp = now.iso8601(6)
            unless accesses.empty?
              db.execute("INSERT OR IGNORE INTO metadata (name, value) VALUES ('verified_at', ?)", [stamp])
            end
            unless events.empty?
              db.execute("INSERT INTO metadata (name, value) VALUES ('last_notification_at', ?) ON CONFLICT(name) DO UPDATE SET value = excluded.value", [stamp])
            end
          end
        end
        @cached = nil
      end
      {accepted: accesses.size, ignored: events.size - accesses.size, compatible: parsed.size}
    rescue SQLite3::Exception, SystemCallError, IOError => e
      report_failure(e)
      raise UnsafeOperation, 'Registry access storage is unavailable; notification can be retried'
    end

    private

    def delivery_reason(meta)
      return 'notifications_verified' if meta['verified_at']
      meta['last_notification_at'] ? 'access_not_verified' : 'delivery_not_verified'
    end

    def signature
      [path, "#{path}-wal"].map do |file|
        stat = File.lstat(file)
        raise UnsafeOperation, 'Symbolic links are not allowed for registry access storage' if stat.symlink?
        [stat.dev, stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]
      rescue Errno::ENOENT
        nil
      end
    end

    def database
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      [path, "#{path}-wal", "#{path}-shm", "#{path}-journal"].each do |file|
        raise UnsafeOperation, 'Symbolic links are not allowed for registry access storage' if File.symlink?(file)
      end
      File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600).close
      db = SQLite3::Database.new(path)
      db.busy_timeout = 500
      version = db.get_first_value('PRAGMA user_version')
      raise UnsafeOperation, 'Unsupported registry access database version' unless [0, 1].include?(version)
      db.execute('PRAGMA journal_mode = WAL')
      if version.zero?
        db.transaction(:immediate) do
          db.execute_batch(<<~SQL)
            CREATE TABLE IF NOT EXISTS metadata (name TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS accesses (
              repository TEXT NOT NULL, digest TEXT NOT NULL, tag TEXT NOT NULL,
              occurred_at INTEGER NOT NULL, ip TEXT, method TEXT NOT NULL, kind TEXT NOT NULL,
              PRIMARY KEY (repository, digest, tag)
            );
            PRAGMA user_version = 1;
          SQL
        end
      end
      yield db
    ensure
      db&.close
    end

    def parse_event(event, now)
      return unless event.is_a?(Hash) && %w[pull push].include?(event['action']) && event['target'].is_a?(Hash)
      target = event['target']
      repo = @storage.repository(target['repository'])
      return unless repo.bytesize <= 1024 && target['digest'].is_a?(String) && target['digest'].start_with?('sha256:')
      sha = @storage.digest(target['digest'].delete_prefix('sha256:'))
      stamp = event['timestamp']
      return unless stamp.is_a?(String) && stamp.bytesize <= 80 && stamp.match?(/T.*(?:Z|[+-]\d\d:\d\d)\z/)
      time = Time.iso8601(stamp)
      return if time > now + 300 || time.year < 1970
      kind = event_kind(target)
      return unless kind
      request = event['request'].is_a?(Hash) ? event['request'] : {}
      method = request['method'] || 'UNKNOWN'
      result = {access: nil}
      return result unless event['action'] == 'pull' && %w[GET HEAD UNKNOWN].include?(method)
      tag = kind == 'manifest' ? target['tag'].to_s : ''
      @storage.tag_name(tag) unless tag.empty?
      result[:access] = {repository: repo, digest: sha, tag: tag, at: (time.to_r * 1_000_000).to_i,
                         ip: client_ip(request['addr']), method: method, kind: kind}
      result
    rescue InvalidInput, ArgumentError, URI::InvalidURIError
      nil
    end

    def event_kind(target)
      return 'manifest' if MANIFEST_TYPES.include?(target['mediaType'])
      url = target['url']
      if url.is_a?(String) && url.bytesize <= 8192
        path = URI.parse(url).path.to_s
        return 'manifest' if path.start_with?('/v2/') && path.include?('/manifests/')
        return 'blob' if path.start_with?('/v2/') && path.include?('/blobs/')
      end
      'blob' if target['mediaType'] == 'application/octet-stream'
    end

    def client_ip(value)
      return unless value.is_a?(String) && value.bytesize <= 128 && !value.include?('/')
      host = value
      if value.start_with?('[') || value.count(':') == 1
        uri = URI.parse("http://#{value}")
        return if uri.userinfo || !uri.hostname || !uri.path.to_s.empty? || uri.query || uri.fragment
        host = uri.hostname
      end
      IPAddr.new(host).to_s
    rescue URI::InvalidURIError, ArgumentError
      nil
    end

    def report_failure(error)
      return if @last_error == error.message
      @last_error = error.message
      RegistryExplorer.log('Registry access history unavailable', {error: error.message}, level: :warn)
    end
  end
end

require 'date'
require 'tempfile'
require_relative 'support'

module RegistryExplorer
  class AutoCleanup
    DAY = 86_400
    LAUNCH_WINDOW = 60
    STATE_LIMIT = 4096
    attr_reader :configuration

    def self.parse(value)
      return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)
      raise InvalidInput, 'REGISTRY_AUTO_CLEANUP must be JSON' unless value.is_a?(String)
      config = JSON.parse(value, symbolize_names: true)
      raise InvalidInput, 'REGISTRY_AUTO_CLEANUP must be a JSON object' unless config.is_a?(Hash)
      unknown = config.keys - %i[time_utc keep_last keep_days]
      raise InvalidInput, "Unknown REGISTRY_AUTO_CLEANUP fields: #{unknown.join(', ')}" unless unknown.empty?
      unless config[:time_utc].is_a?(String) && config[:time_utc].match?(/\A(?:[01]\d|2[0-3]):[0-5]\d\z/)
        raise InvalidInput, 'REGISTRY_AUTO_CLEANUP time_utc must be HH:MM in UTC'
      end
      %i[keep_last keep_days].each do |key|
        next if config[key].nil?
        raise InvalidInput, "REGISTRY_AUTO_CLEANUP #{key} must be a positive integer or null" unless config[key].is_a?(Integer) && config[key].positive?
      end
      raise InvalidInput, 'REGISTRY_AUTO_CLEANUP requires keep_last or keep_days' if config.values_at(:keep_last, :keep_days).all?(&:nil?)
      RegistryExplorer.freeze_data(config)
    rescue JSON::ParserError
      raise InvalidInput, 'REGISTRY_AUTO_CLEANUP contains invalid JSON'
    end

    def initialize(runtime, configuration, clock: -> { Time.now.utc })
      @runtime, @configuration, @clock = runtime, configuration, clock
      @hour, @minute = configuration.fetch(:time_utc).split(':').map(&:to_i)
      @lock_path = "#{runtime.storage.lock_path}.auto-cleanup.lock"
      @state_path = "#{runtime.storage.lock_path}.auto-cleanup.json"
      @mutex, @condition = Mutex.new, ConditionVariable.new
      @pid = Process.pid
    end

    def next_run(after = @clock.call)
      utc = after.getutc
      scheduled = Time.utc(utc.year, utc.month, utc.day, @hour, @minute)
      scheduled > utc ? scheduled : scheduled + DAY
    end

    def start
      @mutex.synchronize do
        if @pid != Process.pid
          @pid, @thread, @condition = Process.pid, nil, ConditionVariable.new
        end
        raise UnsafeOperation, 'Registry cleanup scheduler is stopped' if @stopped
        return self if @thread&.alive?
        scheduled = next_run
        @thread = Thread.new { run(scheduled) }
        RegistryExplorer.log('Automatic registry cleanup enabled; concurrent pushes may corrupt registry data',
                             configuration.merge(next_run_utc: scheduled.iso8601), level: :warn)
      end
      self
    end

    def running? = @pid == Process.pid && @thread&.alive? == true

    def stop
      thread = @mutex.synchronize do
        @stopped = true
        @condition.broadcast
        @thread
      end
      thread&.join
    end

    private

    def run(scheduled)
      Thread.current.name = 'registry-auto-cleanup'
      while wait_until(scheduled)
        begin
          now = @clock.call
          if now >= scheduled && now < scheduled + LAUNCH_WINDOW
            run_scheduled(scheduled)
          else
            RegistryExplorer.log('Automatic registry cleanup skipped: scheduled time was missed', {scheduled_at: scheduled.iso8601}, level: :warn)
          end
        rescue StandardError => e
          RegistryExplorer.log('Automatic registry cleanup failed', {scheduled_at: scheduled.iso8601, error: e.message}, level: :error)
        end
        scheduled = next_run([@clock.call, scheduled].max)
      end
    end

    def wait_until(scheduled)
      @mutex.synchronize do
        until @stopped
          delay = scheduled - @clock.call
          return true if delay <= 0
          @condition.wait(@mutex, [delay, LAUNCH_WINDOW].min)
        end
        false
      end
    end

    def run_scheduled(scheduled)
      FileUtils.mkdir_p(File.dirname(@lock_path))
      File.open(@lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
        next unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        state = read_state
        day = scheduled.getutc.strftime('%Y-%m-%d')
        if state['last_attempt'] && state['last_attempt'] >= day
          RegistryExplorer.log('Automatic registry cleanup skipped: day already attempted', {scheduled_at: scheduled.iso8601})
          next
        end
        # Claim before mutation: crashes and failures must not trigger replica retries.
        write_state(state.merge('last_attempt' => day))
        conditions = {at_least_to_retain_number: configuration[:keep_last]}
        conditions[:deadline_to_retain] = (scheduled - (configuration[:keep_days] * DAY)).utc.iso8601 if configuration[:keep_days]
        RegistryExplorer.log('Automatic registry cleanup started', configuration.merge(scheduled_at: scheduled.iso8601, conditions: conditions))
        result = @runtime.maintenance.clean_registry(conditions)
        write_state({'last_attempt' => day, 'last_success' => day})
        RegistryExplorer.log('Automatic registry cleanup completed', result.merge(scheduled_at: scheduled.iso8601))
        result
      end
    end

    def read_state
      return {} unless File.exist?(@state_path) || File.symlink?(@state_path)
      contents = File.open(@state_path, File::RDONLY | File::NOFOLLOW) { |file| file.read(STATE_LIMIT + 1) }
      raise UnsafeOperation, 'Automatic registry cleanup state is too large' if contents.bytesize > STATE_LIMIT
      state = JSON.parse(contents)
      unless state.is_a?(Hash) && (state.keys - %w[last_attempt last_success]).empty? && state['last_attempt']
        raise UnsafeOperation, 'Invalid automatic registry cleanup state'
      end
      state.each_value do |value|
        raise UnsafeOperation, 'Invalid automatic registry cleanup state date' unless value.is_a?(String) && Date.iso8601(value).iso8601 == value
      end
      if state['last_success'] && state['last_success'] > state['last_attempt']
        raise UnsafeOperation, 'Automatic registry cleanup success date exceeds attempt date'
      end
      state
    rescue JSON::ParserError, Date::Error
      raise UnsafeOperation, 'Invalid automatic registry cleanup state'
    end

    def write_state(state)
      Tempfile.create(['.registry-auto-cleanup-', '.json'], File.dirname(@state_path)) do |file|
        JSON.dump(state, file)
        file.flush
        file.fsync
        File.rename(file.path, @state_path)
      end
      File.open(File.dirname(@state_path), File::RDONLY) { |directory| directory.fsync }
    end
  end
end

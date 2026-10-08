require_relative 'snapshot'
require_relative 'blob_store'

module RegistryExplorer
  class SnapshotManager
    attr_reader :last_snapshot, :last_error

    def initialize(storage, auto_refresh: true, interval: 1800)
      raise InvalidInput, 'Cache refresh interval must be positive' unless interval.is_a?(Numeric) && interval.positive?
      @storage, @auto_refresh, @interval = storage, auto_refresh, interval
      @blobs = BlobStore.new(storage)
      @mutex = Mutex.new
      @queue = Queue.new
      @pid = Process.pid
    end

    def refresh(timeout: 120, full: true)
      ticket = @mutex.synchronize do
        raise UnsafeOperation, 'Registry snapshot manager is stopped' if @stopped
        start_worker
        unless @pending
          context = OpenTelemetry::Context.current if defined?(OpenTelemetry::Context)
          @pending = {mutex: Mutex.new, done: false, full: full, context: context}
          @queue << :refresh
        end
        @pending[:full] ||= full
        @pending
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        finished, result, error = ticket[:mutex].synchronize { ticket.values_at(:done, :result, :error) }
        raise error if finished && error
        return result if finished
        raise UnsafeOperation, 'Timed out waiting for a fresh registry snapshot' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.002
      end
    end

    def build(full: true)
      stats = {json_parsed: 0, json_reused: 0}
      result = RegistryExplorer.measure(stats, :refresh_total) do
        stats[:full_scan] = full || @last_snapshot.nil?
        scan = @storage.scan(stats, previous: stats[:full_scan] ? nil : @last_snapshot.scan)
        signature = scan_signature(scan)
        previous = @last_snapshot
        if previous && previous.signature == signature
          stats[:snapshot_reused] = true
          # Cached views stay immutable; this generation records a fresh disk validation.
          previous.with_stats(stats)
        else
          graph = ManifestGraph.new(@storage, @blobs, scan, stats)
          stats[:stored_blobs] = scan[:inventory].size
          scan[:inventory_signature] = Digest::SHA256.hexdigest(Marshal.dump(scan[:inventory])) unless stats[:full_scan]
          signature = scan_signature(scan)
          stats[:snapshot_reused] = false
          Snapshot.new(scan, graph, stats, signature)
        end
      end
      # Phase timing is added after the measured block, so publish a separate frozen copy.
      result = result.with_stats(stats)
      RegistryExplorer.log('Registry snapshot refreshed', result.stats)
      result
    end

    def invalidate
      @mutex.synchronize { @last_snapshot = nil }
    end

    def stop
      thread = @mutex.synchronize do
        @stopped = true
        @queue << :stop if @thread&.alive?
        @thread
      end
      thread&.join
    end

    def json(sha, snapshot)
      @storage.with_lock do
        info = @storage.blob_info(sha)
        inventory = snapshot.scan[:inventory].merge(sha => info)
        @blobs.json(sha, inventory, {json_parsed: 0, json_reused: 0})
      end
    end

    private

    def scan_signature(scan)
      Digest::SHA256.hexdigest(Marshal.dump([scan[:repositories], scan[:inventory_signature], scan[:errors]]))
    end

    def start_worker
      if @pid != Process.pid
        @pid, @queue, @pending, @thread = Process.pid, Queue.new, nil, nil
      end
      return if @thread&.alive?
      @thread = Thread.new do
        Thread.current.name = 'registry-snapshots'
        loop do
          message = @queue.pop(timeout: @auto_refresh ? @interval : nil)
          break if message == :stop
          ticket = @mutex.synchronize { current = @pending; @pending = nil; current }
          begin
            operation = lambda do
              @storage.with_lock do
                snapshot = build(full: ticket ? ticket[:full] : true)
                # Publish before releasing the read lock: a writer must invalidate after us.
                @mutex.synchronize { @last_snapshot, @last_error = snapshot, nil }
                snapshot
              end
            end
            result = ticket && ticket[:context] ? OpenTelemetry::Context.with_current(ticket[:context]) { operation.call } : operation.call
            ticket[:mutex].synchronize { ticket.merge!(done: true, result: result) } if ticket
          rescue StandardError => e
            @mutex.synchronize { @last_error = e }
            RegistryExplorer.log('Registry refresh failed', {error: e.message}, level: :error)
            ticket[:mutex].synchronize { ticket.merge!(done: true, error: e) } if ticket
          end
        end
      end
    end
  end
end

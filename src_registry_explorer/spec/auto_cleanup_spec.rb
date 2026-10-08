require_relative '../backend/runtime'

RSpec.describe RegistryExplorer::AutoCleanup do
  around do |example|
    Dir.mktmpdir('registry-auto-cleanup-') do |root|
      @root, @runtime = root, runtime(root)
      @now = Time.utc(2025, 5, 2)
      begin
        example.run
      ensure
        @scheduler&.stop
        @runtime.stop
      end
    end
  end

  def scheduler(**options)
    config = described_class.parse(JSON.generate({time_utc: '00:00', keep_last: 2, keep_days: 30}.merge(options)))
    @scheduler = described_class.new(@runtime, config, clock: -> { @now })
  end

  def state_path = "#{@runtime.storage.lock_path}.auto-cleanup.json"
  def run_scheduled(cleaner = @scheduler, at = @now) = cleaner.send(:run_scheduled, at)

  def wait_for
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
    until yield
      raise 'Timed out waiting for scheduler' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.002
    end
  end

  def wake
    @scheduler.instance_variable_get(:@mutex).synchronize do
      @scheduler.instance_variable_get(:@condition).broadcast
    end
  end

  it 'disables cleanup for an absent or empty environment setting' do
    [nil, '', '  '].each { |value| expect(described_class.parse(value)).to be_nil }
    expect(@runtime.cleanup).to be_nil
  end

  it 'accepts combined, count-only and date-only policies with null or omitted fields' do
    [{keep_last: 3, keep_days: 30}, {keep_last: 3}, {keep_last: 3, keep_days: nil},
     {keep_days: 30}, {keep_days: 30, keep_last: nil}].each do |policy|
      config = described_class.parse(JSON.generate(policy.merge(time_utc: '01:30')))
      expect(config).to include(time_utc: '01:30')
      expect(config).to be_frozen
      expect(config[:time_utc]).to be_frozen
    end
  end

  it 'rejects malformed, incomplete and ambiguous configurations' do
    invalid = ['{', 'null', '[]', 'true', '1', '{}', '{"keep_last":2}',
               '{"time_utc":"00:00"}', '{"time_utc":"00:00","keep_last":null,"keep_days":null}',
               '{"time_utc":"00:00","keep_last":2,"enabled":true}']
    ['0', '-1', '1.5', 'true', 'false', '"10"', '"unlimited"'].each do |value|
      %w[keep_last keep_days].each { |key| invalid << "{\"time_utc\":\"00:00\",\"#{key}\":#{value}}" }
    end
    [nil, 0, '24:00', '12:60', '1:30', '00:00Z', '00:00 UTC', ' 00:00', "00:00\n"].each do |time|
      invalid << JSON.generate({time_utc: time, keep_last: 2})
    end
    invalid.each do |value|
      expect { described_class.parse(value) }.to raise_error(RegistryExplorer::InvalidInput), value
    end
  end

  it 'rejects automatic cleaning in read-only mode before starting any worker' do
    expect do
      RegistryExplorer::Runtime.new(root: @root, auto_cleanup: '{"time_utc":"00:00","keep_last":2}')
    end.to raise_error(RegistryExplorer::InvalidInput, /READ_ONLY_MODE=false/)
    expect(File).not_to exist(state_path)
  end

  it 'calculates the next daily UTC time independently of local offsets and skips startup catch-up' do
    cleaner = scheduler(time_utc: '01:30')
    expect(cleaner.next_run(Time.iso8601('2025-05-02T04:29:59+03:00'))).to eq(Time.utc(2025, 5, 2, 1, 30))
    expect(cleaner.next_run(Time.iso8601('2025-05-02T04:30:00+03:00'))).to eq(Time.utc(2025, 5, 3, 1, 30))
    expect(cleaner.next_run(Time.utc(2025, 12, 31, 23, 59))).to eq(Time.utc(2026, 1, 1, 1, 30))
  end

  it 'runs at the configured time without any HTTP request and shuts down promptly' do
    @now = Time.utc(2025, 5, 1, 23, 59, 59)
    scheduler
    finished = Queue.new
    allow(@runtime.maintenance).to receive(:clean_registry) { |conditions| finished << conditions; {blobs: 0} }
    @scheduler.start
    @scheduler.start
    expect(@scheduler).to be_running
    @now = Time.utc(2025, 5, 2)
    wake
    wait_for { !finished.empty? }
    expect(finished.pop).to eq({at_least_to_retain_number: 2, deadline_to_retain: '2025-04-02T00:00:00Z'})
    wait_for { File.exist?(state_path) && JSON.parse(File.read(state_path))['last_success'] == '2025-05-02' }
    @scheduler.stop
    expect(@scheduler).not_to be_running
    expect { @scheduler.start }.to raise_error(RegistryExplorer::UnsafeOperation, /stopped/)
  end

  it 'uses the scheduled instant for the cutoff even when execution starts later' do
    scheduler(keep_last: nil)
    at = @now
    @now += 20
    expect(@runtime.maintenance).to receive(:clean_registry).with(
      {at_least_to_retain_number: nil, deadline_to_retain: '2025-04-02T00:00:00Z'}
    ).and_return({blobs: 0})
    run_scheduled(@scheduler, at)
  end

  it 'waits for active cleanup to finish during shutdown' do
    @now = Time.utc(2025, 5, 1, 23, 59, 59)
    scheduler
    ready, release, stopped = Queue.new, Queue.new, Queue.new
    allow(@runtime.maintenance).to receive(:clean_registry) { ready << true; release.pop; {blobs: 0} }
    @scheduler.start
    @now = Time.utc(2025, 5, 2)
    wake
    ready.pop
    stopping = Thread.new { @scheduler.stop; stopped << true }
    begin
      wait_for { @scheduler.instance_variable_get(:@stopped) }
      expect(stopped).to be_empty
    ensure
      release << true
      stopping.join
    end
    expect(JSON.parse(File.read(state_path))['last_success']).to eq('2025-05-02')
  end

  it 'survives a job failure and runs again on the next scheduled day' do
    @now = Time.utc(2025, 5, 1, 23, 59, 59)
    scheduler
    failed = Queue.new
    calls = 0
    allow(@runtime.maintenance).to receive(:clean_registry) do
      calls += 1
      raise IOError, 'injected scheduled failure' if calls == 1
      {blobs: 0}
    end
    allow(RegistryExplorer).to receive(:log).and_call_original
    allow(RegistryExplorer).to receive(:log).with('Automatic registry cleanup failed', anything, level: :error) { failed << true }
    @scheduler.start
    @now = Time.utc(2025, 5, 2)
    wake
    wait_for { !failed.empty? }
    wait_for { @scheduler.instance_variable_get(:@thread).status == 'sleep' }
    @now = Time.utc(2025, 5, 3)
    wake
    wait_for { JSON.parse(File.read(state_path))['last_success'] == '2025-05-03' }
    expect(calls).to eq(2)
    expect(@scheduler).to be_running
  end

  it 'skips a missed launch window rather than cleaning after a forward clock jump' do
    @now = Time.utc(2025, 5, 1, 23, 59, 59)
    scheduler
    expect(@runtime.maintenance).not_to receive(:clean_registry)
    skipped = Queue.new
    allow(RegistryExplorer).to receive(:log).and_call_original
    expect(RegistryExplorer).to receive(:log).with(/scheduled time was missed/, anything, level: :warn) { skipped << true }
    @scheduler.start
    @now = Time.utc(2025, 5, 2, 12)
    wake
    wait_for { !skipped.empty? }
    @scheduler.stop
    expect(File).not_to exist(state_path)
  end

  it 'does not run early when the clock moves backwards' do
    @now = Time.utc(2025, 5, 1, 23, 59, 59)
    scheduler
    expect(@runtime.maintenance).not_to receive(:clean_registry)
    @scheduler.start
    @now = Time.utc(2025, 5, 1, 22)
    wake
    @scheduler.stop
    expect(File).not_to exist(state_path)
  end

  it 'records successful days durably and does not repeat across independent replicas or restarts' do
    scheduler
    expect(@runtime.maintenance).to receive(:clean_registry).once.and_return({blobs: 0})
    run_scheduled
    replica = described_class.new(@runtime, @scheduler.configuration)
    expect(run_scheduled(replica)).to be_nil
    expect(run_scheduled(@scheduler, @now - described_class::DAY)).to be_nil
    expect(JSON.parse(File.read(state_path))).to eq({'last_attempt' => '2025-05-02', 'last_success' => '2025-05-02'})
  end

  it 'uses a nonblocking election lock so simultaneous workers do not repeat the job' do
    scheduler
    replica = described_class.new(@runtime, @scheduler.configuration)
    ready, release = Queue.new, Queue.new
    allow(@runtime.maintenance).to receive(:clean_registry) { ready << true; release.pop; {blobs: 0} }
    worker = Thread.new { run_scheduled }
    begin
      ready.pop
      expect(run_scheduled(replica)).to be_nil
    ensure
      release << true
      worker.join
    end
    expect(@runtime.maintenance).to have_received(:clean_registry).once
  end

  it 'claims failures without marking success or retrying them from another replica that day' do
    scheduler
    allow(@runtime.maintenance).to receive(:clean_registry).and_raise(IOError, 'injected failure')
    expect { run_scheduled }.to raise_error(IOError)
    state = JSON.parse(File.read(state_path))
    expect(state).to eq({'last_attempt' => '2025-05-02'})
    expect(run_scheduled).to be_nil
    allow(@runtime.maintenance).to receive(:clean_registry).and_return({blobs: 0})
    run_scheduled(@scheduler, @now + described_class::DAY)
    expect(JSON.parse(File.read(state_path))['last_success']).to eq('2025-05-03')
  end

  it 'fails closed on corrupt, oversized or invalid shared state before attempting cleanup' do
    scheduler
    expect(@runtime.maintenance).not_to receive(:clean_registry)
    ['{', '{}', '{"last_attempt":"not-a-date"}', '{"last_attempt":1}',
     '{"last_attempt":"2025-02-30"}', '{"last_attempt":"2025-05-01","last_success":"2025-05-02"}',
     'x' * (described_class::STATE_LIMIT + 1)].each do |contents|
      File.write(state_path, contents)
      expect { run_scheduled }.to raise_error(RegistryExplorer::UnsafeOperation)
    end
  end

  it 'refuses shared state symlinks without modifying their target' do
    scheduler
    target = File.join(@root, 'state-target')
    File.write(target, '{}')
    File.symlink(target, state_path)
    expect(@runtime.maintenance).not_to receive(:clean_registry)
    expect { run_scheduled }.to raise_error(Errno::ELOOP)
    expect(File.read(target)).to eq('{}')
  end

  it 'restarts its background worker after a fork and coordinates through the same daily state' do
    scheduler
    @scheduler.start
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      begin
        @scheduler.start
        writer.write(@scheduler.running?.to_s)
        @scheduler.stop
      ensure
        writer.close
      end
      exit! 0
    end
    writer.close
    expect(reader.read).to eq('true')
    Process.wait(pid)
    reader.close
    expect(@scheduler).to be_running
  end

  it 'starts the configured default runtime before any request and deduplicates across processes' do
    scheduler
    run_scheduled
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      begin
        RegistryExplorer::Runtime.remove_instance_variable(:@default) if RegistryExplorer::Runtime.instance_variable_defined?(:@default)
        ENV['REGISTRY_ROOT'] = @root
        ENV['READ_ONLY_MODE'] = 'false'
        ENV['REGISTRY_AUTO_CLEANUP'] = JSON.generate(@scheduler.configuration)
        service = RegistryExplorer::Runtime.default
        skipped = service.cleanup.send(:run_scheduled, @now).nil?
        writer.write(JSON.generate({running: service.cleanup.running?, skipped: skipped}))
        service.stop
      ensure
        writer.close
      end
      exit! 0
    end
    writer.close
    expect(JSON.parse(reader.read)).to eq({'running' => true, 'skipped' => true})
    Process.wait(pid)
    reader.close
  end

  it 'places coordination files next to a custom shared storage lock' do
    custom = RegistryExplorer::Runtime.new(root: @root, read_only: false, lock_path: File.join(@root, 'locks/shared'))
    cleaner = described_class.new(custom, described_class.parse('{"time_utc":"00:00","keep_last":1}'))
    run_scheduled(cleaner)
    expect(File).to exist(File.join(@root, 'locks/shared.auto-cleanup.json'))
    expect(File).to exist(File.join(@root, 'locks/shared.auto-cleanup.lock'))
  ensure
    custom&.stop
  end
end

RSpec.describe 'Combined registry retention and collection' do
  around do |example|
    Dir.mktmpdir('registry-scheduled-retention-') do |root|
      @root, @runtime = root, runtime(root)
      begin
        example.run
      ensure
        @runtime.stop
      end
    end
  end

  it 'keeps count/date union, current and undated history while collecting newly and previously orphaned blobs' do
    old_layer = blob(@root, 'obsolete layer')
    old = image(@root, layer: old_layer)
    middle = image(@root, created: '2025-04-15T00:00:00Z')
    recent = image(@root, created: '2025-04-25T00:00:00Z')
    unknown = image(@root, created: nil)
    current = image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'nested/app', 'main', current, history: [old, middle, recent, unknown])
    unused = blob(@root, 'previously orphaned')
    @runtime.refresh
    allow(@runtime.storage).to receive(:with_lock).and_call_original
    allow(@runtime.manager).to receive(:build).and_call_original
    result = @runtime.maintenance.clean_registry({at_least_to_retain_number: 2, deadline_to_retain: '2025-04-02T00:00:00Z'})
    expect(@runtime.storage).to have_received(:with_lock).with(write: true).once
    expect(@runtime.manager).to have_received(:build).once
    expect(result[:tags_examined]).to eq(1)
    expect(result[:indexes]).to eq(1)
    expect(result[:blobs]).to be >= 3
    [old, old_layer, unused].each { |sha| expect(File).not_to exist(@runtime.storage.blob_path(sha)) }
    expect(@runtime.manager.last_snapshot).to be_nil
    expect(@runtime.refresh.tag('nested/app', 'main')[:index_Nodes].map { |entry| entry[:node].sha256 }).to contain_exactly(current, recent, middle, unknown)
    expect(@runtime.maintenance.clean_registry({at_least_to_retain_number: 2, deadline_to_retain: '2025-04-02T00:00:00Z'})[:blobs]).to eq(0)
  end

  it 'supports count-only retention without applying a date window' do
    old = image(@root)
    middle = image(@root, created: '2025-02-01T00:00:00Z')
    current = image(@root, created: '2025-03-01T00:00:00Z')
    tag(@root, 'app', 'main', current, history: [old, middle])
    @runtime.maintenance.clean_registry({at_least_to_retain_number: 2})
    expect(@runtime.refresh.tag('app', 'main')[:index_Nodes].map { |entry| entry[:node].sha256 }).to eq([current, middle])
    expect(File).not_to exist(@runtime.storage.blob_path(old))
  end

  it 'supports date-only retention while always protecting an older current image' do
    current = image(@root)
    old = image(@root, created: '2025-02-01T00:00:00Z')
    boundary = image(@root, created: '2025-04-02T00:00:00Z')
    tag(@root, 'app', 'main', current, history: [old, boundary])
    @runtime.maintenance.clean_registry({deadline_to_retain: '2025-04-02T00:00:00Z'})
    expect(@runtime.refresh.tag('app', 'main')[:index_Nodes].map { |entry| entry[:node].sha256 }).to eq([current, boundary])
    expect(File).not_to exist(@runtime.storage.blob_path(old))
  end

  it 'protects an old history digest current for another tag and a layer shared across repositories' do
    shared_layer = blob(@root, 'shared layer')
    old = image(@root, layer: shared_layer)
    current = image(@root, created: '2025-05-01T00:00:00Z')
    other = image(@root, created: '2025-02-01T00:00:00Z', layer: shared_layer)
    tag(@root, 'app', 'moving', current, history: [old])
    tag(@root, 'app', 'release', old)
    tag(@root, 'other/app', 'main', other)
    @runtime.maintenance.clean_registry({at_least_to_retain_number: 1})
    snapshot = @runtime.refresh
    expect(snapshot.tag('app', 'moving')[:index_Nodes].size).to eq(1)
    expect(snapshot.tag('app', 'release')[:current_index_sha256]).to eq(old)
    expect(snapshot.problem_blobs).to be_empty
    [old, other, shared_layer].each { |sha| expect(File).to exist(@runtime.storage.blob_path(sha)) }
    expect(File).to exist(File.join(@runtime.storage.revision_path('app', old), 'link'))
  end

  it 'protects untagged OCI referrers and their payloads during the combined sweep' do
    current = image(@root)
    payload = blob(@root, 'signature')
    artifact = blob(@root, {mediaType: 'application/vnd.oci.artifact.manifest.v1+json', artifactType: 'application/example',
                            subject: descriptor(current, 'application/vnd.oci.image.manifest.v1+json'),
                            blobs: [descriptor(payload, 'application/octet-stream')]})
    repo = tag(@root, 'app', 'main', current)
    link(File.join(repo, '_manifests/revisions/sha256', artifact, 'link'), artifact)
    unused = blob(@root, 'unused')
    @runtime.maintenance.clean_registry({at_least_to_retain_number: 1})
    [current, artifact, payload].each { |sha| expect(File).to exist(@runtime.storage.blob_path(sha)) }
    expect(File).not_to exist(@runtime.storage.blob_path(unused))
  end

  it 'fails closed before mutation if retained dependencies or creation timestamps are invalid' do
    broken = image(@root, created: 'invalid date')
    current = image(@root, created: '2025-05-01T00:00:00Z')
    repo = tag(@root, 'app', 'main', current, history: [broken])
    unused = blob(@root, 'unused')
    expect { @runtime.maintenance.clean_registry({at_least_to_retain_number: 1}) }.to raise_error(RegistryExplorer::InvalidInput)
    expect(File).to exist(File.join(repo, '_manifests/tags/main/index/sha256', broken))
    expect(File).to exist(@runtime.storage.blob_path(unused))
    File.delete(@runtime.storage.blob_path(current))
    expect { @runtime.maintenance.clean_registry({deadline_to_retain: '2025-01-01'}) }.to raise_error(RegistryExplorer::InvalidInput)
  end

  it 'refuses physical cleanup of incomplete retained graphs' do
    tag(@root, 'app', 'main', 'a' * 64)
    unused = blob(@root, 'unused')
    expect { @runtime.maintenance.clean_registry({at_least_to_retain_number: 1}) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File).to exist(@runtime.storage.blob_path(unused))
  end

  it 'enforces read-only mode and requires at least one retention condition' do
    expect { @runtime.maintenance.clean_registry({}) }.to raise_error(RegistryExplorer::InvalidInput)
    allow(@runtime).to receive(:read_only).and_return(true)
    expect { @runtime.maintenance.clean_registry({at_least_to_retain_number: 1}) }.to raise_error(RegistryExplorer::ReadOnlyError)
  end
end

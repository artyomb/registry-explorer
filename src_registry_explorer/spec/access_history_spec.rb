require 'open3'
require 'rbconfig'
require_relative '../backend/runtime'

RSpec.describe RegistryExplorer::AccessHistory do
  around do |example|
    Dir.mktmpdir('registry-access-') do |root|
      @storage = RegistryExplorer::FilesystemRegistry.new(root)
      @path = File.join(root, 'activity.sqlite3')
      @history = described_class.new(@storage, token: 't' * 40, path: @path)
      @now = Time.utc(2026, 12, 3, 10)
      example.run
    end
  end

  def event(sha: 'a' * 64, repo: 'team/app', tag: 'main', at: @now, ip: '192.0.2.12:5522', method: 'GET', kind: 'manifest', action: 'pull')
    {'action' => action, 'timestamp' => at.iso8601(9),
     'target' => {'repository' => repo, 'digest' => "sha256:#{sha}", 'tag' => tag,
                  'mediaType' => kind == 'manifest' ? 'application/vnd.oci.image.manifest.v1+json' : 'application/octet-stream'},
     'request' => {'addr' => ip, 'method' => method}}
  end

  def receive(*events) = @history.receive({'events' => events}, now: @now)

  it 'does no filesystem work when collection is unavailable and distinguishes unverified delivery from no observations' do
    disabled = described_class.new(@storage, enabled: false)
    expect(disabled).not_to be_enabled
    expect(disabled.snapshot.status).to eq('unavailable')
    expect { disabled.receive({'events' => [event]}) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File).not_to exist(disabled.path)
    expect(described_class.new(@storage, path: '').path).to eq(disabled.path)
    expect(@history.snapshot.status).to eq('unverified')
    receive(event(action: 'push', method: 'PUT'))
    expect(@history.snapshot.status).to eq('unverified')
    receive(event(sha: 'b' * 64))
    view = @history.snapshot
    expect(view.status).to eq('available')
    expect(view.digest('a' * 64)).to be_nil
    expect(view.verified_at).to eq(@now.iso8601(6))
  end

  it 'enables collection and stores observations with an absent or empty token' do
    [nil, ''].each do |token|
      anonymous = described_class.new(@storage, token: token, path: @path)
      expect(anonymous).to be_enabled
      expect(anonymous.token).to eq('')
      expect(anonymous.receive({'events' => [event]}, now: @now)).to include(accepted: 1)
      expect(anonymous.snapshot.digest('a' * 64)).to include(ip: '192.0.2.12')
      expect(anonymous.snapshot.status).to eq('available')
    end
  end

  it 'enables collection by default regardless of token presence and supports an explicit deployment opt-out' do
    script = <<~RUBY
      require_relative 'backend/runtime'
      runtime = RegistryExplorer::Runtime.default
      puts JSON.generate(enabled: runtime.access_history.enabled?, status: runtime.access_history.snapshot.status)
      runtime.stop
    RUBY
    [[nil, nil], [nil, ''], [nil, 't' * 40], ['true', nil], ['false', nil], ['false', 't' * 40]].each do |enabled, token|
      env = {'REGISTRY_ROOT' => @storage.root, 'REGISTRY_HOST' => nil, 'READ_ONLY_MODE' => 'true',
             'REGISTRY_ACCESS_ENABLED' => enabled, 'REGISTRY_ACCESS_TOKEN' => token, 'REGISTRY_ACCESS_DB_PATH' => @path,
             'REGISTRY_AUTO_CLEANUP' => '', 'CACHE_AUTO_REFRESH' => 'false',
             'STORAGE_LOCK_PATH' => File.join(@storage.root, '.registry-explorer.lock')}
      output, error, status = Open3.capture3(env, RbConfig.ruby, '-e', script, chdir: File.expand_path('..', __dir__))
      expect(status.success?).to be(true), "Runtime startup failed: #{output}\n#{error}"
      expect(JSON.parse(output)).to eq({'enabled' => enabled != 'false', 'status' => enabled == 'false' ? 'unavailable' : 'unverified'})
    end
    output, error, status = Open3.capture3({'REGISTRY_ACCESS_ENABLED' => 'invalid'}, RbConfig.ruby, '-e', script,
                                         chdir: File.expand_path('..', __dir__))
    expect(status.success?).to be(false), output
    expect(error).to include('REGISTRY_ACCESS_ENABLED must be true or false')
  end

  it 'rejects nonboolean collection settings' do
    [nil, '', 'false', 0].each do |enabled|
      expect { described_class.new(@storage, enabled: enabled) }.to raise_error(RegistryExplorer::InvalidInput)
    end
  end

  it 'records direct manifest, tag, digest and ancestor repository observations without crossing repository boundaries' do
    receive(event, event(repo: 'team/app2', ip: '198.51.100.2', at: @now - 1))
    view = @history.snapshot
    expect(view.digest('a' * 64, repo: 'team/app')[:ip]).to eq('192.0.2.12')
    expect(view.repository('team')[:ip]).to eq('192.0.2.12')
    expect(view.repository('team/app', descendants: false)[:ip]).to eq('192.0.2.12')
    expect(view.repository('team/app2')[:ip]).to eq('198.51.100.2')
    expect(view.digest('a' * 64, repo: 'other')).to be_nil
    expect(view.tag('/team/app', 'main', 'b' * 64)[:digest]).to eq('a' * 64)
    expect(view.repository('team/app3')).to be_nil
  end

  it 'keeps the newest event and its IP together despite duplicates and out-of-order arrival' do
    receive(event(ip: '192.0.2.20'), event(at: @now - 60), event(ip: '192.0.2.20'))
    receive(event(at: @now - 120, ip: '192.0.2.50'))
    row = @history.snapshot.digest('a' * 64)
    expect(row[:ip]).to eq('192.0.2.20')
    expect(row[:at]).to eq((@now.to_r * 1_000_000).to_i)
    SQLite3::Database.new(@path) { |db| expect(db.get_first_value('SELECT COUNT(*) FROM accesses')).to eq(1) }
  end

  it 'does not lose direct tag history when the same image is requested by another tag or digest' do
    receive(event(tag: 'main', at: @now - 3), event(tag: 'release', at: @now - 2), event(tag: nil, at: @now - 1),
            event(sha: 'b' * 64, tag: 'release'))
    view = @history.snapshot
    expect(view.tag('team/app', 'main', 'c' * 64)[:tag]).to eq('main')
    expect(view.tag('team/app', 'release', 'b' * 64)[:digest]).to eq('b' * 64)
    expect(view.tag('team/app', 'other', 'a' * 64)[:tag]).to be_nil
  end

  it 'supports older Docker media types, method-less events, URL-based identification and missing IPs' do
    old = event(method: nil, ip: nil)
    old['target']['mediaType'] = 'application/vnd.docker.distribution.manifest.v1+prettyjws'
    receive(old)
    expect(@history.snapshot.digest('a' * 64)).to include(ip: nil, method: 'UNKNOWN')
    old['target'].delete('mediaType')
    old['target']['url'] = "https://registry.test/v2/team/app/manifests/sha256:#{'a' * 64}"
    expect(receive(old)[:accepted]).to eq(1)
  end

  it 'retains a valid timestamp when a requester address is missing or malformed, and supports IPv6' do
    [nil, 'not-an-ip', '<script>alert(1)</script>', '192.0.2.1:12/path', '192.0.2.1/24'].each do |ip|
      receive(event(ip: ip))
      expect(@history.snapshot.digest('a' * 64)[:ip]).to be_nil
    end
    receive(event(sha: 'b' * 64, ip: '[2001:db8::1]:123', method: 'HEAD'))
    expect(@history.snapshot.digest('b' * 64)).to include(ip: '2001:db8::1', method: 'HEAD')
  end

  it 'records actual blob access without inferring access to other digests sharing that blob' do
    receive(event(kind: 'blob'))
    expect(@history.snapshot.digest('a' * 64)[:kind]).to eq('blob')
    expect(@history.snapshot.digest('b' * 64)).to be_nil
  end

  it 'acknowledges unsupported events without incorrectly confirming access capability' do
    expect(receive({'action' => 'pull', 'target' => {}})).to include(accepted: 0, compatible: 0)
    expect(@history.snapshot).to have_attributes(status: 'unverified', reason: 'access_not_verified')
    expect(receive(event(at: @now + 301), event(repo: '../escape'))[:accepted]).to eq(0)
    expect { @history.receive({'events' => 'wrong'}) }.to raise_error(RegistryExplorer::InvalidInput)
    expect { @history.receive({'events' => Array.new(1001) { event }}) }.to raise_error(RegistryExplorer::InvalidInput)
  end

  it 'persists across restarts and observes writes from another worker without registry cache invalidation' do
    receive(event)
    other = described_class.new(@storage, token: 't' * 40, path: @path)
    expect(other.snapshot.digest('a' * 64)[:ip]).to eq('192.0.2.12')
    other.receive({'events' => [event(sha: 'b' * 64)]}, now: @now)
    expect(@history.snapshot.digest('b' * 64)).not_to be_nil
    @history.snapshot
    cached = @history.snapshot
    expect(@history.snapshot).to equal(cached)
    expect(cached.digest('a' * 64)).to be_frozen
  end

  it 'handles simultaneous collectors without corrupting data' do
    workers = Array.new(4) { described_class.new(@storage, token: 't' * 40, path: @path) }
    threads = workers.each_with_index.map do |worker, i|
      Thread.new { worker.receive({'events' => [event(sha: i.to_s * 64)]}, now: @now) }
    end
    threads.each(&:value)
    4.times { |i| expect(@history.snapshot.digest(i.to_s * 64)).not_to be_nil }
  end

  it 'allows a forked worker to write after a view has been cached in the parent' do
    receive(event)
    @history.snapshot
    pid = fork do
      receive(event(sha: 'b' * 64))
      exit! 0
    end
    Process.wait(pid)
    expect($?.success?).to eq(true)
    expect(@history.snapshot.digest('b' * 64)).not_to be_nil
  end

  it 'degrades gracefully for an unwritable path, a corrupt database and unsupported schema' do
    File.binwrite(@path, 'not a database')
    expect(@history.snapshot).to have_attributes(status: 'unavailable', reason: 'storage_unavailable')
    expect { receive(event) }.to raise_error(RegistryExplorer::UnsafeOperation)
    bad = described_class.new(@storage, token: 't' * 40, path: File.join(@path, 'child'))
    expect(bad.snapshot.status).to eq('unavailable')
  end

  it 'does not modify an access database created by an unsupported newer schema' do
    SQLite3::Database.new(@path) { |db| db.execute('PRAGMA user_version = 2') }
    original = File.binread(@path)
    expect(@history.snapshot.status).to eq('unavailable')
    expect { receive(event) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File.binread(@path)).to eq(original)
  end

  it 'rejects symlink destinations without modifying their target' do
    original = File.join(File.dirname(@path), 'original')
    File.write(original, 'preserved')
    File.symlink(original, @path)
    expect(@history.snapshot.status).to eq('unavailable')
    expect { receive(event) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File.read(original)).to eq('preserved')
  end

  it 'rejects weak or invalid shared secrets' do
    ['short', ' ', 'x' * 513, "#{'x' * 40}\n"].each do |token|
      expect { described_class.new(@storage, token: token) }.to raise_error(RegistryExplorer::InvalidInput)
    end
  end
end

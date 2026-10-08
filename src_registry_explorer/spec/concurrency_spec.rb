require_relative '../backend/runtime'
require_relative '../backend/request_context'

RSpec.describe 'Snapshot concurrency' do
  around do |example|
    Dir.mktmpdir('registry-concurrency-') do |root|
      @root, @runtime = root, runtime(root)
      begin
        example.run
      ensure
        @runtime.stop
      end
    end
  end

  it 'recovers after refresh failure without replacing the last valid generation' do
    tag(@root, 'app', 'main', image(@root))
    first = @runtime.refresh
    allow(@runtime.storage).to receive(:scan).and_raise(IOError, 'injected scan failure')
    expect { @runtime.refresh }.to raise_error(IOError)
    expect(@runtime.manager.last_snapshot).to equal(first)
    allow(@runtime.storage).to receive(:scan).and_call_original
    expect(@runtime.refresh.problem_blobs).to be_empty
    expect(@runtime.manager.last_error).to be_nil
  end

  it 'gives a late fresh request a scan begun after that request arrived' do
    old = image(@root)
    tag(@root, 'app', 'main', old)
    started, release = Queue.new, Queue.new
    calls = 0
    allow(@runtime.storage).to receive(:scan).and_wrap_original do |method, *args, **kwargs|
      scan = method.call(*args, **kwargs)
      calls += 1
      if calls == 1
        started << true
        release.pop
      end
      scan
    end
    first = Thread.new { @runtime.refresh }
    started.pop
    current = image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'app', 'main', current, history: [old])
    second = Thread.new { @runtime.refresh }
    sleep 0.01
    release << true
    expect(first.value.tag('app', 'main')[:current_index_sha256]).to eq(old)
    expect(second.value.tag('app', 'main')[:current_index_sha256]).to eq(current)
    expect(calls).to eq(2)
  end

  it 'isolates overlapping request fibers and pins their snapshot' do
    tag(@root, 'app', 'main', image(@root))
    endpoint = ->(_env) do
      context = RegistryExplorer::RequestContext.current
      context.session = {attestations_exploring: Fiber[:mode]}
      first = context.current_snapshot
      Fiber.yield
      [context.attestations?, context.current_snapshot.equal?(first)]
    end
    app = RegistryExplorer::RequestContext.new(endpoint, runtime: @runtime)
    first = Fiber.new { Fiber[:mode] = true; app.call({}) }
    second = Fiber.new { Fiber[:mode] = false; app.call({}) }
    first.resume
    second.resume
    expect(first.resume).to eq([true, true])
    expect(second.resume).to eq([false, true])
    expect(RegistryExplorer::RequestContext.current).to be_nil
  end

  it 'serializes storage writers across independent storage instances' do
    second = RegistryExplorer::FilesystemRegistry.new(@root)
    ready, release, entered = Queue.new, Queue.new, Queue.new
    reader = Thread.new { @runtime.storage.with_lock { ready << true; release.pop } }
    ready.pop
    writer = Thread.new { second.with_lock(write: true) { entered << true } }
    sleep 0.02
    expect(entered).to be_empty
    release << true
    reader.join
    writer.join
    expect(entered.pop).to be true
  end

  it 'rejects work after shutdown rather than losing a queued request' do
    @runtime.refresh
    @runtime.stop
    expect { @runtime.refresh }.to raise_error(RegistryExplorer::UnsafeOperation, /stopped/)
  end

  it 'never publishes a pre-cleanup generation after a writer invalidates it' do
    old, live = image(@root), image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'app', 'main', live, history: [old])
    started, release = Queue.new, Queue.new
    first = true
    allow(@runtime.manager).to receive(:build).and_wrap_original do |method, **kwargs|
      result = method.call(**kwargs)
      if first
        first = false
        started << true
        release.pop
      end
      result
    end
    reader = Thread.new { @runtime.refresh }
    started.pop
    writer = Thread.new { @runtime.maintenance.clean_tags([['app', 'main']], {at_least_to_retain_number: 1}) }
    release << true
    reader.join
    writer.join
    expect(@runtime.manager.last_snapshot).to be_nil
    expect(@runtime.refresh.tag('app', 'main')[:index_Nodes].size).to eq(1)
  end

  it 'starts a fresh worker after a Falcon-style fork' do
    tag(@root, 'app', 'main', image(@root))
    @runtime.refresh
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      begin
        result = @runtime.refresh
        @runtime.stop
        writer.write(result.images.size.to_s)
      ensure
        writer.close
      end
      exit! 0
    end
    writer.close
    expect(reader.read).to eq('1')
    Process.wait(pid)
    reader.close
  end
end

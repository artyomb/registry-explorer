require_relative 'support/registry_fixture'
require_relative '../backend/runtime'

RSpec.describe 'Registry backend' do
  include RegistryFixture
  around do |example|
    Dir.mktmpdir('registry-backend-') do |root|
      @root = root
      @runtime = runtime(root)
      begin
        example.run
      ensure
        @runtime.stop
      end
    end
  end

  it 'keeps a digest current for another tag when cleaning history' do
    old = image(@root)
    current = image(@root, created: '2025-03-01T00:00:00Z')
    tag(@root, 'nested/app', 'moving', current, history: [old])
    tag(@root, 'nested/app', 'release', old)
    @runtime.maintenance.clean_tags([['nested/app', 'moving']], {at_least_to_retain_number: 1})
    expect(File).to exist(@runtime.storage.blob_path(old))
    expect(File).to exist(File.join(@root, 'repositories/nested/app/_manifests/revisions/sha256', old, 'link'))
    snapshot = @runtime.refresh
    expect(snapshot.tag('nested/app', 'release')[:current_index_sha256]).to eq(old)
    expect(snapshot.tag('nested/app', 'release')[:problem_blobs]).to be_empty
  end

  it 'retains the newest historical versions, not the oldest' do
    oldest = image(@root)
    middle = image(@root, created: '2025-02-01T00:00:00Z')
    latest = image(@root, created: '2025-03-01T00:00:00Z')
    tag(@root, 'app', 'main', latest, history: [oldest, middle])
    @runtime.maintenance.clean_tags([['app', 'main']], {at_least_to_retain_number: 2})
    expect(@runtime.refresh.tag('app', 'main')[:index_Nodes].map { |entry| entry[:node].sha256 }).to eq([latest, middle])
  end

  it 'revalidates garbage collection candidates instead of trusting the browser' do
    live = image(@root)
    unused = blob(@root, 'unused')
    tag(@root, 'app', 'main', live)
    result = @runtime.maintenance.collect([live, unused], discard_history: true)
    expect(result[:blobs]).to eq(1)
    expect(result[:skipped]).to eq(1)
    expect(File).to exist(@runtime.storage.blob_path(live))
    expect(File).not_to exist(@runtime.storage.blob_path(unused))
  end

  it 'protects current roots even with a missing history index and revision link' do
    live = image(@root)
    repo = tag(@root, 'app', 'main', live)
    FileUtils.rm_rf(File.join(repo, '_manifests/tags/main/index'))
    FileUtils.rm_rf(File.join(repo, '_manifests/revisions/sha256', live))
    expect(@runtime.maintenance.collect([live], discard_history: true)[:blobs]).to eq(0)
    expect(File).to exist(@runtime.storage.blob_path(live))
  end

  it 'fails closed when the current graph is incomplete' do
    missing = 'a' * 64
    tag(@root, 'app', 'main', missing)
    unused = blob(@root, 'unused')
    expect { @runtime.maintenance.collect([unused], discard_history: true) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File).to exist(@runtime.storage.blob_path(unused))
  end

  it 'rejects unsafe paths and enforces read-only mode below the HTTP layer' do
    expect { @runtime.maintenance.collect(['../../outside']) }.to raise_error(RegistryExplorer::InvalidInput)
    reader = runtime(@root, read_only: true)
    expect { reader.maintenance.collect([]) }.to raise_error(RegistryExplorer::ReadOnlyError)
    reader.stop
  end

  it 'finds repositories nested under another repository' do
    live = image(@root)
    tag(@root, 'app', 'main', live)
    tag(@root, 'app/nested', 'main', live)
    expect(@runtime.refresh.images.map { |entry| entry[:name] }).to eq(['/app', '/app/nested'])
  end

  it 'includes a parent repository in its subtree size without counting shared bytes twice' do
    parent = image(@root)
    child = image(@root, created: '2025-03-01T00:00:00Z')
    tag(@root, 'app', 'main', parent)
    tag(@root, 'app/nested', 'main', child)
    snapshot = @runtime.refresh
    folder = snapshot.tree.find { |entry| entry[:name] == 'app' }
    expect(folder[:required_blobs]).to eq(snapshot.required_blobs)
    expect(snapshot.size(folder[:required_blobs])).to eq(snapshot.size(snapshot.required_blobs))
  end

  it 'reuses unchanged JSON but sees removed and restored data on fresh reads' do
    live = image(@root)
    tag(@root, 'app', 'main', live)
    first = @runtime.refresh
    second = @runtime.refresh
    expect(second.stats[:json_parsed]).to eq(0)
    expect(second.stats[:snapshot_reused]).to be true
    expect(second.graph).to equal(first.graph)
    path = @runtime.storage.blob_path(live)
    data = File.binread(path)
    File.delete(path)
    expect(@runtime.refresh.tag('app', 'main')[:problem_blobs]).to include(live)
    File.binwrite(path, data)
    expect(@runtime.refresh.tag('app', 'main')[:problem_blobs]).to be_empty
    expect(first.tag('app', 'main')[:problem_blobs]).to be_empty
  end

  it 'preserves all historical metadata and complete environment values' do
    old = image(@root)
    live = image(@root, created: '2025-03-01T00:00:00Z')
    tag(@root, 'app', 'main', live, history: [old])
    entries = @runtime.refresh.tag('app', 'main')[:index_Nodes]
    expect(entries.map { |entry| entry[:build_info][:created_at] }).to eq(['2025-03-01T00:00:00Z', '2025-01-01T00:00:00Z'])
    expect(entries.first[:build_info][:environment]).to eq(['VALUE=one=two'])
  end
end

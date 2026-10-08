require 'faraday'
require 'digest'
require_relative '../../backend/runtime'

RSpec.describe 'Registry 3 integration with a disposable backup', :registry_integration do
  before(:all) do
    root = ENV['INTEGRATION_REGISTRY_ROOT']
    skip 'Set INTEGRATION_REGISTRY_ROOT and INTEGRATION_REGISTRY_URL to a disposable /tmp copy' unless root
    raise 'Integration data must be a disposable /tmp copy, never the original backup' unless File.realpath(root).start_with?('/tmp/registry-explorer-integration-')
    @runtime = RegistryExplorer::Runtime.new(root: root, read_only: false, auto_refresh: false,
                                            registry_url: ENV.fetch('INTEGRATION_REGISTRY_URL'))
    @http = Faraday.new(url: ENV.fetch('INTEGRATION_REGISTRY_URL')) { |http| http.options.timeout = 15; http.adapter :net_http }
    snapshot = @runtime.refresh
    test_tags = snapshot.scan[:repositories].filter_map do |repo, data|
      [repo, 'registry-explorer-integration-retag'] if data[:tags].key?('registry-explorer-integration-retag')
    end
    @runtime.maintenance.delete_tags(test_tags) unless test_tags.empty?
  end

  after(:all) { @runtime&.stop }

  it 'keeps every current tag, overlapping history digest and reachable blob available after retention and GC' do
    snapshot = @runtime.refresh
    current = snapshot.scan[:repositories].flat_map { |repo, data| data[:tags].map { |tag, info| [repo, tag, info[:current]] } }
    overlaps = current.map(&:last).to_set & snapshot.scan[:repositories].values.flat_map do |data|
      data[:tags].values.flat_map { |info| (info[:linked] - Set[info[:current]]).to_a }
    end.to_set
    expect(current.size).to eq(83)
    expect(overlaps.size).to eq(46)
    verify_current(current, snapshot)
    selected = current.map { |repo, tag, _| [repo, tag] }
    before = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = @runtime.maintenance.clean_tags(selected, {at_least_to_retain_number: 1})
    cleanup_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - before) * 1000).round(2)
    remaining = @runtime.refresh
    candidates = remaining.scan[:inventory].keys.to_set - remaining.protected_blobs
    before = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    collected = @runtime.maintenance.collect(candidates.to_a)
    gc_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - before) * 1000).round(2)
    final = @runtime.refresh
    expect(final.problem_blobs).to be_empty
    expect(overlaps - final.scan[:inventory].keys.to_set).to be_empty
    verify_current(current, final)
    expect(@runtime.maintenance.collect(candidates.to_a)[:blobs]).to eq(0)
    puts JSON.generate({integration: 'backup', current_tags: current.size, shared_history_current: overlaps.size,
                        retained_blobs: final.scan[:inventory].size, retention: result, retention_ms: cleanup_ms,
                        collection: collected, collection_ms: gc_ms})
  end

  it 'retags the exact original manifest bytes through the real registry API' do
    snapshot = @runtime.refresh
    repo, data = snapshot.scan[:repositories].first
    name, info = data[:tags].first
    sha = info[:current]
    @runtime.maintenance.retag(repo, name, 'registry-explorer-integration-retag', sha)
    response = @http.get("/v2/#{repo}/manifests/registry-explorer-integration-retag") do |request|
      request.headers['Accept'] = snapshot.graph.node(sha).node_type
    end
    expect(response.status).to eq(200)
    expect(Digest::SHA256.hexdigest(response.body)).to eq(sha)
    expect(response.headers['docker-content-digest']).to eq("sha256:#{sha}")
    @runtime.maintenance.delete_tags([[repo, 'registry-explorer-integration-retag']])
    expect(@runtime.refresh.tag(repo, name)[:problem_blobs]).to be_empty
  end

  def verify_current(current, snapshot)
    checked = Set.new
    current.each do |repo, tag, sha|
      response = @http.get("/v2/#{repo}/manifests/#{tag}") { |request| request.headers['Accept'] = snapshot.graph.node(sha).node_type }
      expect(response.status).to eq(200), "Manifest #{repo}:#{tag} returned #{response.status}"
      expect(Digest::SHA256.hexdigest(response.body)).to eq(sha)
      snapshot.graph.node(sha).get_included_blobs.each do |digest|
        next unless checked.add?([repo, digest])
        node = snapshot.graph.node(digest)
        is_manifest = (RegistryExplorer::ManifestGraph::INDEX_TYPES + RegistryExplorer::ManifestGraph::MANIFEST_TYPES).include?(node.node_type)
        resource = is_manifest ? 'manifests' : 'blobs'
        response = @http.head("/v2/#{repo}/#{resource}/sha256:#{digest}") { |request| request.headers['Accept'] = node.node_type if is_manifest }
        expect(response.status).to eq(200), "Blob #{repo}@#{digest} returned #{response.status}"
      end
    end
  end
end

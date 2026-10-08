require 'faraday'
require 'digest'
require 'stringio'
require 'zlib'
require 'rubygems/package'
require_relative '../../backend/runtime'

RSpec.describe 'Real registry mutation contracts', :registry_integration do
  before do
    root = ENV['INTEGRATION_REGISTRY_ROOT']
    skip 'Set integration root and URL for a disposable registry' unless root
    raise 'Unsafe integration root' unless File.realpath(root).start_with?('/tmp/registry-explorer-integration-')
    @runtime = RegistryExplorer::Runtime.new(root: root, read_only: false, auto_refresh: false, registry_url: ENV.fetch('INTEGRATION_REGISTRY_URL'))
    @http = Faraday.new(url: ENV.fetch('INTEGRATION_REGISTRY_URL')) { |http| http.options.timeout = 15; http.adapter :net_http }
    @repo = 'registry-explorer-integration/api'
  end

  after { @runtime&.stop }

  it 'protects multi-platform children, native referrers and shared current manifests through real API calls' do
    tar = StringIO.new(''.b)
    Gem::Package::TarWriter.new(tar) { |writer| writer.add_file_simple('integration.txt', 0o644, 5) { |file| file.write('hello') } }
    tar_bytes = tar.string
    compressed = StringIO.new(''.b)
    gzip = Zlib::GzipWriter.new(compressed)
    gzip.write(tar_bytes)
    gzip.close
    layer = upload(compressed.string, 'application/vnd.oci.image.layer.v1.tar+gzip')
    manifests = %w[amd64 arm64].map do |arch|
      config = upload(JSON.generate({created: '2026-10-07T00:00:00Z', architecture: arch, os: 'linux', config: {},
                                     rootfs: {type: 'layers', diff_ids: ["sha256:#{Digest::SHA256.hexdigest(tar_bytes)}"]}, history: [{created_by: 'integration'}]}),
                      'application/vnd.oci.image.config.v1+json')
      put_manifest({schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json', config: config, layers: [layer]}).merge(platform: {os: 'linux', architecture: arch})
    end
    index = put_manifest({schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json', manifests: manifests}, 'main')
    put_manifest(JSON.parse(@http.get("/v2/#{@repo}/manifests/#{manifests.first[:digest]}") { |r| r.headers['Accept'] = manifests.first[:mediaType] }.body, symbolize_names: true), 'shared')
    signature = upload('example signature', 'application/octet-stream')
    empty_config = upload('{}', 'application/vnd.oci.image.config.v1+json')
    referrer = put_manifest({schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json', artifactType: 'application/example.signature',
                             subject: manifests.first.reject { |key, _| key == :platform }, config: empty_config, layers: [signature]})
    # Distribution accepts OCI subjects but does not expose the referrers API route.
    response = @http.get("/v2/#{@repo}/manifests/#{referrer[:digest]}") { |r| r.headers['Accept'] = referrer[:mediaType] }
    expect(response.status).to eq(200)
    expect(JSON.parse(response.body).dig('subject', 'digest')).to eq(manifests.first[:digest])
    digests = ([index, referrer, layer, signature, empty_config] + manifests).map { |desc| desc[:digest].delete_prefix('sha256:') }
    expect(@runtime.maintenance.collect(digests, discard_history: true)[:blobs]).to eq(0)
    expect { @runtime.maintenance.delete_tags([[@repo, 'shared']], soft: false) }.to raise_error(RegistryExplorer::UnsafeOperation, /another retained/)
    @runtime.maintenance.retag(@repo, 'main', 'copy', index[:digest].delete_prefix('sha256:'))
    response = @http.head("/v2/#{@repo}/manifests/copy") { |r| r.headers['Accept'] = index[:mediaType] }
    expect(response.headers['docker-content-digest']).to eq(index[:digest])
    @runtime.maintenance.delete_tags([[@repo, 'copy']])
    disposable_config = upload(JSON.generate({architecture: 'amd64', os: 'linux', config: {Env: ['DISPOSABLE=true']},
                                               rootfs: {type: 'layers', diff_ids: ["sha256:#{Digest::SHA256.hexdigest(tar_bytes)}"]}}), 'application/vnd.oci.image.config.v1+json')
    disposable = put_manifest({schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json', config: disposable_config, layers: [layer]}, 'delete-test')
    @runtime.maintenance.delete_tags([[@repo, 'delete-test']], soft: false)
    expect(@http.head("/v2/#{@repo}/manifests/#{disposable[:digest]}") { |r| r.headers['Accept'] = disposable[:mediaType] }.status).to eq(404)
    snapshot = @runtime.refresh
    expect(snapshot.tag(@repo, 'main')[:problem_blobs]).to be_empty
    # Keep the image available for a separate docker pull verification.
    puts JSON.generate({integration: 'api', image: "#{ENV.fetch('INTEGRATION_REGISTRY_URL').delete_prefix('http://')}/#{@repo}:main",
                        digest: index[:digest], protected_referrer: referrer[:digest]})
  end

  def upload(bytes, type)
    sha = Digest::SHA256.hexdigest(bytes)
    response = @http.post("/v2/#{@repo}/blobs/uploads/")
    expect(response.status).to eq(202)
    location = URI(response.headers.fetch('location'))
    location.query = URI.encode_www_form(URI.decode_www_form(location.query || '') + [['digest', "sha256:#{sha}"]])
    expect(@http.put(location.to_s, bytes, {'Content-Type' => 'application/octet-stream'}).status).to eq(201)
    {mediaType: type, digest: "sha256:#{sha}", size: bytes.bytesize}
  end

  def put_manifest(content, tag = nil)
    bytes = JSON.generate(content)
    sha = Digest::SHA256.hexdigest(bytes)
    response = @http.put("/v2/#{@repo}/manifests/#{tag || "sha256:#{sha}"}", bytes, {'Content-Type' => content[:mediaType]})
    expect(response.status).to eq(201), "Manifest PUT failed: #{response.status} #{response.body}"
    {mediaType: content[:mediaType], digest: "sha256:#{sha}", size: bytes.bytesize}
  end
end

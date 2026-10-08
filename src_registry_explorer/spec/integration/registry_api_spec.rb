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

  it 'runs scheduled retention and GC while preserving a historical digest current for another tag' do
    @repo = 'registry-explorer-integration/scheduled'
    old_config = upload(JSON.generate({created: '2020-01-01T00:00:00Z', architecture: 'amd64', os: 'linux',
                                      config: {}, rootfs: {type: 'layers', diff_ids: []}}), 'application/vnd.oci.image.config.v1+json')
    old_manifest = {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json', config: old_config, layers: []}
    old = put_manifest(old_manifest, 'moving')
    put_manifest(old_manifest, 'release')
    new_config = upload(JSON.generate({created: '2026-10-08T00:00:00Z', architecture: 'amd64', os: 'linux',
                                      config: {}, rootfs: {type: 'layers', diff_ids: []}}), 'application/vnd.oci.image.config.v1+json')
    current = put_manifest(old_manifest.merge(config: new_config), 'moving')
    orphan = upload('unreferenced integration blob', 'application/octet-stream')
    configuration = RegistryExplorer::AutoCleanup.parse('{"time_utc":"00:00","keep_last":1,"keep_days":null}')
    cleaner = RegistryExplorer::AutoCleanup.new(@runtime, configuration)
    FileUtils.rm_f("#{@runtime.storage.lock_path}.auto-cleanup.json")
    result = cleaner.send(:run_scheduled, Time.now.utc)
    expect(result[:blobs]).to be >= 1
    # Distribution may retain descriptor metadata after out-of-process filesystem GC.
    expect(File).not_to exist(@runtime.storage.blob_path(orphan[:digest].delete_prefix('sha256:')))
    [['release', old], ['moving', current]].each do |name, manifest|
      response = @http.get("/v2/#{@repo}/manifests/#{name}") { |request| request.headers['Accept'] = manifest[:mediaType] }
      expect(response.status).to eq(200)
      expect(response.headers['docker-content-digest']).to eq(manifest[:digest])
      expect(Digest::SHA256.hexdigest(response.body)).to eq(manifest[:digest].delete_prefix('sha256:'))
    end
    expect(File).not_to exist(File.join(@runtime.storage.tag_path(@repo, 'moving'), 'index/sha256', old[:digest].delete_prefix('sha256:')))
    expect(@runtime.refresh.problem_blobs).to be_empty
    expect(cleaner.send(:run_scheduled, Time.now.utc)).to be_nil
  end

  it 'warns about broken attestations during real deletion and scheduled GC without losing runnable or shared history data' do
    @repo = 'registry-explorer-integration/attestations'
    type = 'application/vnd.oci.image.manifest.v1+json'
    config_type = 'application/vnd.oci.image.config.v1+json'
    tar = StringIO.new(''.b)
    Gem::Package::TarWriter.new(tar) { |writer| writer.add_file_simple('attestation.txt', 0o644, 5) { |file| file.write('hello') } }
    compressed = StringIO.new(''.b)
    gzip = Zlib::GzipWriter.new(compressed)
    gzip.write(tar.string)
    gzip.close
    layer = upload(compressed.string, 'application/vnd.oci.image.layer.v1.tar+gzip')
    configuration = {created: '2020-01-01T00:00:00Z', architecture: 'amd64', os: 'linux', config: {},
                     rootfs: {type: 'layers', diff_ids: ["sha256:#{Digest::SHA256.hexdigest(tar.string)}"]}}
    config = upload(JSON.generate(configuration), config_type)
    image_content = {schemaVersion: 2, mediaType: type, config: config, layers: [layer]}
    runnable = put_manifest(image_content)
    payload_bytes = JSON.generate({_type: 'https://in-toto.io/Statement/v1', predicateType: 'https://slsa.dev/provenance/v1',
                                   subject: [{name: '_', digest: {sha256: runnable[:digest].delete_prefix('sha256:')}}], predicate: {}})
    payload = upload(payload_bytes, 'application/vnd.in-toto+json')
    compatibility = upload(JSON.generate({architecture: 'unknown', os: 'unknown', rootfs: {type: 'layers', diff_ids: []}}), config_type)
    attestation = put_manifest({schemaVersion: 2, mediaType: type, config: compatibility, layers: [payload]})
    index_content = {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json',
                     manifests: [runnable.merge(platform: {os: 'linux', architecture: 'amd64'}),
                                 attestation.merge(platform: {os: 'unknown', architecture: 'unknown'},
                                                   annotations: {:'vnd.docker.reference.type' => 'attestation-manifest',
                                                                 :'vnd.docker.reference.digest' => runnable[:digest]})]}
    index = put_manifest(index_content, 'moving')
    put_manifest(index_content, 'release')
    current_config = upload(JSON.generate(configuration.merge(created: '2026-10-08T00:00:00Z')), config_type)
    current = put_manifest(image_content.merge(config: current_config), 'moving')
    disposable_config = upload(JSON.generate(configuration.merge(config: {Env: ['DISPOSABLE=true']})), config_type)
    disposable = put_manifest(image_content.merge(config: disposable_config), 'delete-test')
    orphan = upload('unreferenced attestation integration blob', 'application/octet-stream')
    payload_path = @runtime.storage.blob_path(payload[:digest].delete_prefix('sha256:'))
    begin
      File.delete(payload_path)
      deleted = @runtime.maintenance.delete_tags([[@repo, 'delete-test']], soft: false)
      expect(deleted[:attestation_warnings]).to eq(1)
      expect(@http.head("/v2/#{@repo}/manifests/#{disposable[:digest]}") { |r| r.headers['Accept'] = type }.status).to eq(404)
      cleaner = RegistryExplorer::AutoCleanup.new(@runtime, RegistryExplorer::AutoCleanup.parse('{"time_utc":"00:00","keep_last":1}'))
      FileUtils.rm_f("#{@runtime.storage.lock_path}.auto-cleanup.json")
      result = cleaner.send(:run_scheduled, Time.now.utc)
      expect(result[:attestation_warnings]).to eq(1)
      expect(result[:blobs]).to be >= 1
      expect(File).not_to exist(@runtime.storage.blob_path(orphan[:digest].delete_prefix('sha256:')))
      expect(File).not_to exist(File.join(@runtime.storage.tag_path(@repo, 'moving'), 'index/sha256', index[:digest].delete_prefix('sha256:')))
      expect(File).to exist(File.join(@runtime.storage.revision_path(@repo, index[:digest].delete_prefix('sha256:')), 'link'))
      [['release', index], ['moving', current], [runnable[:digest], runnable], [attestation[:digest], attestation]].each do |reference, manifest|
        response = @http.get("/v2/#{@repo}/manifests/#{reference}") { |r| r.headers['Accept'] = manifest[:mediaType] }
        expect(response.status).to eq(200)
        expect(Digest::SHA256.hexdigest(response.body)).to eq(manifest[:digest].delete_prefix('sha256:'))
      end
      [config, current_config, layer, compatibility].each do |desc|
        response = @http.get("/v2/#{@repo}/blobs/#{desc[:digest]}")
        expect(response.status).to eq(200)
        expect(Digest::SHA256.hexdigest(response.body)).to eq(desc[:digest].delete_prefix('sha256:'))
      end
      expect(@runtime.refresh.problem_blobs).to eq(Set[payload[:digest].delete_prefix('sha256:')])
      expect(cleaner.send(:run_scheduled, Time.now.utc)).to be_nil
    ensure
      FileUtils.mkdir_p(File.dirname(payload_path))
      File.binwrite(payload_path, payload_bytes)
    end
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

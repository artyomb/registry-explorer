require_relative '../backend/runtime'

RSpec.describe 'Maintenance with incomplete attestations' do
  around do |example|
    Dir.mktmpdir('registry-attestation-maintenance-') do |root|
      @root, @runtime = root, runtime(root)
      @live = image(root, created: '2025-05-01T00:00:00Z')
      @attested = attested_index(root, runnable: @live)
      tag(root, 'app', 'main', @attested[:index])
      begin
        example.run
      ensure
        @runtime.stop
      end
    end
  end

  def missing(sha) = File.delete(@runtime.storage.blob_path(sha))

  def collect(*digests) = @runtime.maintenance.collect(digests, discard_history: true)

  it 'warns and deletes an unrelated tag without hiding the missing attestation in health checks' do
    missing(@attested[:payload])
    other = image(@root, created: '2025-04-01T00:00:00Z')
    tag(@root, 'other', 'main', other)
    allow(RegistryExplorer).to receive(:log)
    expect(RegistryExplorer).to receive(:log).with(/incomplete attestation metadata/,
                                                 hash_including(attestation_warnings: 1), level: :warn)
    result = @runtime.maintenance.delete_tags([['other', 'main']])
    expect(result[:tags]).to eq(1)
    expect(result[:attestation_warnings]).to eq(1)
    expect(File).not_to exist(@runtime.storage.tag_path('other', 'main'))
    expect(@runtime.refresh.problem_blobs).to eq(Set[@attested[:payload]])
    [@live, @attested[:index], @attested[:attestation], @attested[:config]].each do |sha|
      expect(File).to exist(@runtime.storage.blob_path(sha))
    end
  end

  it 'allows hard API deletion of an unrelated tag with an attestation warning' do
    missing(@attested[:payload])
    other = image(@root, created: '2025-04-01T00:00:00Z')
    tag(@root, 'other', 'main', other)
    client = instance_double(RegistryExplorer::RegistryClient)
    allow(@runtime).to receive(:client).and_return(client)
    expect(client).to receive(:delete_manifest).with('other', other, 'application/vnd.oci.image.manifest.v1+json')
    expect(@runtime.maintenance.delete_tags([['other', 'main']], soft: false)[:attestation_warnings]).to eq(1)
  end

  it 'deletes history without removing an attested digest current for another tag' do
    missing(@attested[:payload])
    tag(@root, 'app', 'moving', @live, history: [@attested[:index]])
    result = @runtime.maintenance.delete_images([['app', 'moving', @attested[:index]]])
    expect(result[:indexes]).to eq(1)
    expect(result[:revisions]).to eq(0)
    expect(result[:attestation_warnings]).to eq(1)
    expect(File).to exist(File.join(@runtime.storage.revision_path('app', @attested[:index]), 'link'))
    expect(@runtime.refresh.tag('app', 'main')[:current_index_sha256]).to eq(@attested[:index])
    expect(collect(@attested[:index], @attested[:attestation], @live)[:blobs]).to eq(0)
  end

  it 'still rejects hard deletion of a digest owned by another retained image' do
    missing(@attested[:payload])
    tag(@root, 'app', 'copy', @attested[:index])
    client = instance_double(RegistryExplorer::RegistryClient)
    allow(@runtime).to receive(:client).and_return(client)
    expect(client).not_to receive(:delete_manifest)
    expect { @runtime.maintenance.delete_tags([['app', 'copy']], soft: false) }.to raise_error(RegistryExplorer::UnsafeOperation, /another retained/)
    expect(File).to exist(@runtime.storage.tag_path('app', 'copy'))
  end

  it 'collects unused blobs while preserving every existing referenced attestation blob' do
    missing(@attested[:payload])
    unused = blob(@root, 'unused')
    result = collect(unused, @attested[:index], @attested[:attestation], @attested[:config], @live)
    expect(result[:blobs]).to eq(1)
    expect(result[:attestation_warnings]).to eq(1)
    expect(File).not_to exist(@runtime.storage.blob_path(unused))
    [@attested[:index], @attested[:attestation], @attested[:config], @live].each do |sha|
      expect(File).to exist(@runtime.storage.blob_path(sha))
    end
  end

  it 'accepts a missing attestation manifest identified by its index descriptor' do
    missing(@attested[:attestation])
    unused = blob(@root, 'unused')
    result = collect(unused)
    expect(result[:blobs]).to eq(1)
    expect(result[:attestation_warnings]).to eq(1)
    expect(@runtime.refresh.problem_blobs).to eq(Set[@attested[:attestation]])
    expect(File).to exist(@runtime.storage.blob_path(@live))
  end

  it 'accepts malformed in-toto JSON and a missing compatibility config with warnings' do
    File.binwrite(@runtime.storage.blob_path(@attested[:payload]), '{')
    missing(@attested[:config])
    unused = blob(@root, 'unused')
    result = collect(unused, @attested[:payload])
    expect(result[:blobs]).to eq(1)
    expect(result[:attestation_warnings]).to eq(2)
    expect(File).to exist(@runtime.storage.blob_path(@attested[:payload]))
  end

  it 'recognizes legacy attestation content without index annotations' do
    missing(@attested[:payload])
    index = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json',
                        manifests: [descriptor(@live, 'application/vnd.oci.image.manifest.v1+json'),
                                    descriptor(@attested[:attestation], 'application/vnd.oci.image.manifest.v1+json')]})
    tag(@root, 'app', 'main', index)
    expect(collect(blob(@root, 'unused'))[:attestation_warnings]).to eq(1)
  end

  it 'protects untagged native attestations, their subject and remaining payloads' do
    native = attested_index(@root, runnable: @live, native: true)
    missing(native[:payload])
    repo = tag(@root, 'app', 'main', @live)
    link(File.join(repo, '_manifests/revisions/sha256', native[:attestation], 'link'), native[:attestation])
    result = collect(native[:attestation], native[:config], @live, blob(@root, 'unused'))
    expect(result[:blobs]).to eq(1)
    expect(result[:attestation_warnings]).to eq(1)
    [native[:attestation], native[:config], @live].each { |sha| expect(File).to exist(@runtime.storage.blob_path(sha)) }
  end

  it 'preserves readable dependencies of a malformed but explicitly identified attestation' do
    native = attested_index(@root, runnable: @live, native: true)
    content = JSON.parse(File.read(@runtime.storage.blob_path(native[:attestation])), symbolize_names: true)
    broken = blob(@root, content.merge(config: 'invalid'))
    repo = tag(@root, 'app', 'main', @live)
    link(File.join(repo, '_manifests/revisions/sha256', broken, 'link'), broken)
    result = collect(broken, native[:payload], @live, blob(@root, 'unused'))
    expect(result[:blobs]).to eq(1)
    expect(result[:attestation_warnings]).to eq(1)
    [broken, native[:payload], @live].each { |sha| expect(File).to exist(@runtime.storage.blob_path(sha)) }
  end

  it 'runs retention and physical collection with broken attestations and shared current history' do
    missing(@attested[:payload])
    old = image(@root, created: '2020-01-01T00:00:00Z', layer: blob(@root, 'obsolete layer'))
    tag(@root, 'app', 'moving', @live, history: [old, @attested[:index]])
    unused = blob(@root, 'unused')
    result = @runtime.maintenance.clean_registry({at_least_to_retain_number: 1})
    expect(result[:attestation_warnings]).to eq(1)
    [old, unused].each { |sha| expect(File).not_to exist(@runtime.storage.blob_path(sha)) }
    [@attested[:index], @live].each { |sha| expect(File).to exist(@runtime.storage.blob_path(sha)) }
    expect(@runtime.refresh.tag('app', 'main')[:current_index_sha256]).to eq(@attested[:index])
    expect(@runtime.refresh.tag('app', 'moving')[:index_Nodes].map { |entry| entry[:node].sha256 }).to eq([@live])
  end

  it 'preserves known digests when an attestation descriptor has an invalid media type' do
    native = attested_index(@root, runnable: @live, native: true)
    content = JSON.parse(File.read(@runtime.storage.blob_path(native[:attestation])), symbolize_names: true)
    broken = blob(@root, content.merge(config: content[:config].merge(mediaType: 42)))
    repo = tag(@root, 'app', 'main', @live)
    link(File.join(repo, '_manifests/revisions/sha256', broken, 'link'), broken)
    result = collect(broken, native[:config], native[:payload], @live, blob(@root, 'unused'))
    expect(result[:blobs]).to eq(1)
    expect(result[:attestation_warnings]).to eq(1)
    [broken, native[:config], native[:payload], @live].each { |sha| expect(File).to exist(@runtime.storage.blob_path(sha)) }
  end

  it 'does not exempt an unannotated unknown-platform manifest just because of its platform' do
    missing(@attested[:attestation])
    index = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json',
                        manifests: [descriptor(@live, 'application/vnd.oci.image.manifest.v1+json'),
                                    descriptor(@attested[:attestation], 'application/vnd.oci.image.manifest.v1+json',
                                               platform: {os: 'unknown', architecture: 'unknown'})]})
    tag(@root, 'app', 'main', index)
    unused = blob(@root, 'unused')
    expect { collect(unused) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File).to exist(@runtime.storage.blob_path(unused))
  end

  it 'still rejects a missing runnable platform manifest before deleting any data' do
    missing(@live)
    missing(@attested[:payload])
    unused = blob(@root, 'unused')
    expect { collect(unused) }.to raise_error(RegistryExplorer::UnsafeOperation, /#{@live}/)
    expect(File).to exist(@runtime.storage.blob_path(unused))
  end

  it 'does not reuse a missing attestation exemption for a runnable layer with the same digest' do
    missing(@attested[:payload])
    runnable = image(@root, layer: @attested[:payload])
    tag(@root, 'other', 'main', runnable)
    unused = blob(@root, 'unused')
    expect { collect(unused) }.to raise_error(RegistryExplorer::UnsafeOperation, /#{@attested[:payload]}/)
    expect(File).to exist(@runtime.storage.blob_path(unused))
  end

  it 'does not exempt an ordinary missing layer inside an annotated manifest' do
    content = JSON.parse(File.read(@runtime.storage.blob_path(@attested[:attestation])), symbolize_names: true)
    altered = blob(@root, content.merge(layers: [descriptor('a' * 64, 'application/vnd.oci.image.layer.v1.tar')]))
    index = JSON.parse(File.read(@runtime.storage.blob_path(@attested[:index])), symbolize_names: true)
    index[:manifests].last[:digest] = "sha256:#{altered}"
    tag(@root, 'app', 'main', blob(@root, index))
    unused = blob(@root, 'unused')
    expect { collect(unused) }.to raise_error(RegistryExplorer::UnsafeOperation, /#{'a' * 64}/)
    expect(File).to exist(@runtime.storage.blob_path(unused))
  end

  it 'does not exempt a broken non-attestation artifact that happens to have in-toto layers' do
    native = attested_index(@root, runnable: @live, native: true)
    content = JSON.parse(File.read(@runtime.storage.blob_path(native[:attestation])), symbolize_names: true)
    other = blob(@root, content.merge(artifactType: 'application/example.signature'))
    repo = tag(@root, 'app', 'main', @live)
    link(File.join(repo, '_manifests/revisions/sha256', other, 'link'), other)
    missing(native[:payload])
    expect { collect(blob(@root, 'unused')) }.to raise_error(RegistryExplorer::UnsafeOperation, /#{native[:payload]}/)
  end

  it 'does not exempt an unreadable attestation when it is also an ordinary runnable layer' do
    native = attested_index(@root, runnable: @live, native: true)
    content = JSON.parse(File.read(@runtime.storage.blob_path(native[:attestation])), symbolize_names: true)
    broken = blob(@root, content.merge(config: 'invalid'))
    repo = tag(@root, 'app', 'main', @live)
    link(File.join(repo, '_manifests/revisions/sha256', broken, 'link'), broken)
    tag(@root, 'other', 'main', image(@root, layer: broken))
    expect { collect(blob(@root, 'unused')) }.to raise_error(RegistryExplorer::UnsafeOperation, /#{broken}/)
  end

  it 'does not exempt a missing subject just because it is marked as in-toto JSON' do
    native = attested_index(@root, runnable: @live, native: true)
    content = JSON.parse(File.read(@runtime.storage.blob_path(native[:attestation])), symbolize_names: true)
    altered = blob(@root, content.merge(subject: descriptor('a' * 64, 'application/vnd.in-toto+json')))
    tag(@root, 'other', 'main', altered)
    expect { collect(blob(@root, 'unused')) }.to raise_error(RegistryExplorer::UnsafeOperation, /#{'a' * 64}/)
  end

  it 'still rejects retagging an incomplete index before calling the registry API' do
    missing(@attested[:payload])
    client = instance_double(RegistryExplorer::RegistryClient)
    allow(@runtime).to receive(:client).and_return(client)
    expect(client).not_to receive(:put_manifest)
    expect { @runtime.maintenance.retag('app', 'main', 'copy', @attested[:index]) }.to raise_error(RegistryExplorer::UnsafeOperation)
  end
end

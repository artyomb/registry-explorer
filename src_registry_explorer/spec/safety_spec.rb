require_relative '../backend/runtime'

RSpec.describe 'Maintenance safety and graph fidelity' do
  around do |example|
    Dir.mktmpdir('registry-safety-') do |root|
      @root, @runtime = root, runtime(root)
      begin
        example.run
      ensure
        @runtime.stop
      end
    end
  end

  it 'protects shared layers across repositories and rechecks a stale preview' do
    layer = blob(@root, 'shared layer')
    old = image(@root, layer: layer)
    live = image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'first/app', 'main', live, history: [old])
    preview = @runtime.refresh.scan[:inventory].keys
    tag(@root, 'second/app', 'release', old)
    @runtime.maintenance.clean_tags([['first/app', 'main']], {at_least_to_retain_number: 1})
    result = @runtime.maintenance.collect(preview, discard_history: true)
    expect(result[:blobs]).to eq(0)
    expect(@runtime.refresh.tag('second/app', 'release')[:problem_blobs]).to be_empty
    expect(File).to exist(@runtime.storage.blob_path(layer))
  end

  it 'makes an empty GC request a no-op and never broadens a requested subset' do
    old, live = image(@root), image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'app', 'main', live, history: [old])
    unused = blob(@root, 'unused')
    expect(@runtime.maintenance.collect([], discard_history: true)[:indexes]).to eq(0)
    @runtime.maintenance.collect([unused], discard_history: true)
    expect(@runtime.refresh.tag('app', 'main')[:index_Nodes].map { |entry| entry[:node].sha256 }).to include(old)
  end

  it 'rejects hard deletion of a digest shared by another current tag before API calls' do
    live = image(@root)
    tag(@root, 'app', 'one', live)
    tag(@root, 'app', 'two', live)
    client = instance_double(RegistryExplorer::RegistryClient)
    allow(@runtime).to receive(:client).and_return(client)
    expect(client).not_to receive(:delete_manifest)
    expect { @runtime.maintenance.delete_tags([['app', 'one']], soft: false) }.to raise_error(RegistryExplorer::UnsafeOperation, /another retained/)
    expect(File).to exist(@runtime.storage.tag_path('app', 'one'))
  end

  it 'retains count and deadline as a union and conservatively keeps undated history' do
    old = image(@root)
    recent = image(@root, created: '2025-04-01T00:00:00Z')
    unknown = image(@root, created: nil)
    current = image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'app', 'main', current, history: [old, recent, unknown])
    @runtime.maintenance.clean_tags([['app', 'main']], {at_least_to_retain_number: 1, deadline_to_retain: '2025-03-01'})
    expect(@runtime.refresh.tag('app', 'main')[:index_Nodes].map { |entry| entry[:node].sha256 }).to contain_exactly(current, recent, unknown)
  end

  it 'keeps both attestation views distinct and does not mutate provenance JSON' do
    live = image(@root)
    payload = {subject: [{name: 'image', digest: {sha256: live}}], predicate: {materials: [{uri: 'external', digest: {sha256: 'f' * 64}}]}}
    attestation = blob(@root, payload)
    config = blob(@root, {})
    attested = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
                            config: descriptor(config, 'application/vnd.oci.image.config.v1+json'),
                            layers: [descriptor(attestation, 'application/vnd.in-toto+json')]})
    index = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json',
                         manifests: [descriptor(live, 'application/vnd.oci.image.manifest.v1+json'), descriptor(attested, 'application/vnd.oci.image.manifest.v1+json')]})
    tag(@root, 'app', 'main', index)
    snapshot = @runtime.refresh
    expect(snapshot.required_blobs(attestations: true)).to include(attestation, config)
    expect(snapshot.required_blobs(attestations: false)).not_to include(attestation, config)
    expect(snapshot.problem_blobs).to be_empty
    expect(@runtime.manager.json(attestation, snapshot)).to eq(payload)
    expect(@runtime.maintenance.collect([attestation, config], discard_history: true)[:blobs]).to eq(0)
  end

  it 'protects native OCI referrers even without a tag of their own' do
    live = image(@root)
    payload = blob(@root, 'signature')
    artifact = blob(@root, {mediaType: 'application/vnd.oci.artifact.manifest.v1+json', artifactType: 'application/example',
                            subject: descriptor(live, 'application/vnd.oci.image.manifest.v1+json'),
                            blobs: [descriptor(payload, 'application/octet-stream')]})
    repo = tag(@root, 'app', 'main', live)
    link(File.join(repo, '_manifests/revisions/sha256', artifact, 'link'), artifact)
    snapshot = @runtime.refresh
    expect(snapshot.protected_blobs(discard_history: true)).to include(artifact, payload)
    expect(@runtime.maintenance.collect([artifact, payload], discard_history: true)[:blobs]).to eq(0)
  end

  it 'fails closed for a malformed referrer of a retained image' do
    live = image(@root)
    artifact = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
                            subject: descriptor(live, 'application/vnd.oci.image.manifest.v1+json'), config: 'invalid', layers: []})
    repo = tag(@root, 'app', 'main', live)
    link(File.join(repo, '_manifests/revisions/sha256', artifact, 'link'), artifact)
    expect { @runtime.maintenance.collect([artifact], discard_history: true) }.to raise_error(RegistryExplorer::UnsafeOperation)
    expect(File).to exist(@runtime.storage.blob_path(artifact))
  end

  it 'keeps shared layer history parent-dependent' do
    layer = blob(@root, 'shared layer')
    old, live = image(@root, layer: layer), image(@root, layer: layer, created: '2025-05-01T00:00:00Z')
    tag(@root, 'app', 'main', live, history: [old])
    entries = @runtime.refresh.tag('app', 'main')[:index_Nodes]
    dates = entries.map { |entry| entry[:node].links.find { |edge| edge[:path].first == :layers }[:node].created_at }
    expect(dates).to eq(['2025-05-01T00:00:00Z', '2025-01-01T00:00:00Z'])
  end

  it 'treats foreign and zstd layers as opaque and does not require external bytes' do
    config = blob(@root, {config: {}})
    layer = blob(@root, "\x28\xb5\x2f\xfdopaque".b)
    remote = 'a' * 64
    manifest = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
                            config: descriptor(config, 'application/vnd.oci.image.config.v1+json'),
                            layers: [descriptor(layer, 'application/vnd.oci.image.layer.v1.tar+zstd'),
                                     descriptor(remote, 'application/vnd.docker.image.rootfs.foreign.diff.tar.gzip', urls: ['https://example.invalid/layer'])]})
    tag(@root, 'app', 'main', manifest)
    snapshot = @runtime.refresh
    expect(snapshot.problem_blobs).to be_empty
    expect(snapshot.protected_blobs).not_to include(remote)
    expect(snapshot.stats[:json_parsed]).to eq(2)
  end

  it 'shows malformed retained manifests as problems and refuses a destructive sweep' do
    malformed = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json', config: 'invalid', layers: []})
    tag(@root, 'app', 'main', malformed)
    expect(@runtime.refresh.problem_blobs).to include(malformed)
    expect { @runtime.maintenance.collect([malformed], discard_history: true) }.to raise_error(RegistryExplorer::UnsafeOperation)
  end

  it 'does not hide manifest dependencies behind malformed or opaque index media types' do
    child = image(@root)
    ['application/octet-stream', {invalid: 'type'}].each_with_index do |type, i|
      index = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json', manifests: [descriptor(child, type)]})
      tag(@root, "app/case#{i}", 'main', index)
      expect(@runtime.refresh.tag("app/case#{i}", 'main')[:problem_blobs]).to include(index)
      expect { @runtime.maintenance.collect([child], discard_history: true) }.to raise_error(RegistryExplorer::UnsafeOperation)
    end
  end

  it 'rejects symlink escape without touching the target' do
    Dir.mktmpdir('outside-registry-') do |outside|
      FileUtils.mkdir_p(File.join(@root, 'repositories'))
      File.symlink(outside, File.join(@root, 'repositories/escape'))
      expect { @runtime.refresh }.to raise_error(RegistryExplorer::InvalidInput, /Symbolic links/)
      expect(Dir.children(outside)).to be_empty
    end
  end

  it 'protects OCI index subjects even when the subject has no tag' do
    subject = image(@root)
    index = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json', manifests: [],
                         subject: descriptor(subject, 'application/vnd.oci.image.manifest.v1+json')})
    tag(@root, 'app', 'artifact', index)
    expect(@runtime.refresh.protected_blobs).to include(subject)
    expect(@runtime.maintenance.collect([subject], discard_history: true)[:blobs]).to eq(0)
  end

  it 'does not reuse a foreign-layer exemption for a missing local dependency' do
    missing = 'a' * 64
    config = blob(@root, {config: {}})
    manifest = blob(@root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
                            config: descriptor(config, 'application/vnd.oci.image.config.v1+json'),
                            layers: [descriptor(missing, 'application/vnd.docker.image.rootfs.foreign.diff.tar.gzip', urls: ['https://example.invalid/layer']),
                                     descriptor(missing, 'application/vnd.oci.image.layer.v1.tar+gzip')]})
    tag(@root, 'app', 'main', manifest)
    expect(@runtime.refresh.problem_blobs).to include(missing)
    expect { @runtime.maintenance.collect([config], discard_history: true) }.to raise_error(RegistryExplorer::UnsafeOperation)
  end

  it 'reports partial removal failures and invalidates the pre-mutation snapshot' do
    old, current = image(@root), image(@root, created: '2025-05-01T00:00:00Z')
    tag(@root, 'app', 'main', current, history: [old])
    @runtime.refresh
    calls = 0
    allow(FileUtils).to receive(:remove_entry_secure).and_wrap_original do |method, *args|
      calls += 1
      raise Errno::EACCES, 'injected failure' if calls == 2
      method.call(*args)
    end
    expect { @runtime.maintenance.clean_tags([['app', 'main']], {at_least_to_retain_number: 1}) }.to raise_error(RegistryExplorer::UnsafeOperation, /after 1 entries/)
    expect(@runtime.manager.last_snapshot).to be_nil
    expect(@runtime.refresh.tag('app', 'main')[:current_index_sha256]).to eq(current)
  end
end

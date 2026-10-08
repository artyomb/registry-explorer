require 'digest'
require 'fileutils'
require 'json'
require 'tmpdir'

module RegistryFixture
  def blob(root, content)
    data = content.is_a?(String) ? content : JSON.generate(content)
    digest = Digest::SHA256.hexdigest(data)
    path = File.join(root, 'blobs/sha256', digest[0, 2], digest, 'data')
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, data)
    digest
  end

  def image(root, created: '2025-01-01T00:00:00Z', layer: nil, env: ['VALUE=one=two'])
    layer ||= blob(root, "opaque layer")
    config = blob(root, {created: created, os: 'linux', architecture: 'amd64',
                        config: {Env: env}, history: [{created: created, created_by: 'RUN test'}]})
    blob(root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
                config: descriptor(config, 'application/vnd.oci.image.config.v1+json'),
                layers: [descriptor(layer, 'application/vnd.oci.image.layer.v1.tar')]})
  end

  def descriptor(digest, type, **extra)
    {digest: "sha256:#{digest}", mediaType: type, size: 1}.merge(extra)
  end

  def attested_index(root, runnable:, native: false)
    type = 'application/vnd.oci.image.manifest.v1+json'
    payload = blob(root, {_type: 'https://in-toto.io/Statement/v1', predicateType: 'https://slsa.dev/provenance/v1',
                          subject: [{name: '_', digest: {sha256: runnable}}], predicate: {}})
    config = blob(root, native ? {} : {os: 'unknown', architecture: 'unknown', rootfs: {type: 'layers', diff_ids: []}})
    config_type = native ? 'application/vnd.oci.empty.v1+json' : 'application/vnd.oci.image.config.v1+json'
    content = {schemaVersion: 2, mediaType: type, config: descriptor(config, config_type),
               layers: [descriptor(payload, 'application/vnd.in-toto+json')]}
    content.merge!(artifactType: 'application/vnd.docker.attestation.manifest.v1+json', subject: descriptor(runnable, type)) if native
    attestation = blob(root, content)
    annotations = {:'vnd.docker.reference.type' => 'attestation-manifest', :'vnd.docker.reference.digest' => "sha256:#{runnable}"}
    index = blob(root, {schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json',
                        manifests: [descriptor(runnable, type, platform: {os: 'linux', architecture: 'amd64'}),
                                    descriptor(attestation, type, annotations: annotations, platform: {os: 'unknown', architecture: 'unknown'})]})
    {index: index, attestation: attestation, payload: payload, config: config, runnable: runnable}
  end

  def link(path, digest)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "sha256:#{digest}")
  end

  def tag(root, repository, name, current, history: [])
    repo = File.join(root, 'repositories', repository)
    %w[_uploads _layers/sha256 _manifests/revisions/sha256].each { |part| FileUtils.mkdir_p(File.join(repo, part)) }
    tag_path = File.join(repo, '_manifests/tags', name)
    link(File.join(tag_path, 'current/link'), current)
    ([current] + history).uniq.each do |digest|
      link(File.join(tag_path, 'index/sha256', digest, 'link'), digest)
      link(File.join(repo, '_manifests/revisions/sha256', digest, 'link'), digest)
    end
    repo
  end

  def runtime(root, read_only: false)
    RegistryExplorer::Runtime.new(root: root, read_only: read_only, auto_refresh: false)
  end
end

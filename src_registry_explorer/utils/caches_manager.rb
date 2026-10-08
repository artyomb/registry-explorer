require_relative '../backend/runtime'
require_relative '../backend/request_context'
require_relative 'Node'

class CachesManager
  def self.runtime = RegistryExplorer::RequestContext.current&.runtime || RegistryExplorer::Runtime.default

  def self.snapshot
    context = RegistryExplorer::RequestContext.current
    context ? context.current_snapshot : (runtime.manager.last_snapshot || runtime.refresh)
  end

  def self.attestations? = RegistryExplorer::RequestContext.current&.attestations? != false
  def self.json_blob_content(sha) = runtime.manager.json(runtime.storage.digest(sha), snapshot)
  def self.blob_size(sha) = snapshot.scan[:inventory].dig(sha, :size) || -1
  def self.get_index_sha256(path) = runtime.storage.read_link(path)
  def self.get_repo_size(_path, blobs) = snapshot.size(blobs)
  def self.build_metadata(sha) = snapshot.index(sha, attestations: attestations?)[:build_info]

  def self.get_node(type, sha, size = nil)
    snapshot.graph.node(sha, attestations: attestations?, type: type, declared_size: size)
  end

  def self.find_node(sha) = get_node(nil, sha)
  def self.start_auto_refresh = nil

  def self.execute_refresh_pipeline
    context = RegistryExplorer::RequestContext.current
    result = context ? context.fresh : runtime.refresh
    if ENV['CACHE_DIAGNOSTICS'] == 'true'
      warm = runtime.refresh
      RegistryExplorer.log('Registry cold/warm comparison', {first: result.stats, warm: warm.stats})
    end
    result
  end
end

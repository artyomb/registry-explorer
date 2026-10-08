require_relative 'time_measurer'
require_relative 'caches_manager'

$base_path = RegistryExplorer::Runtime.default.storage.root
$registry_host = ENV['REGISTRY_HOST']
$read_only_mode = RegistryExplorer::Runtime.default.read_only
$reg_host = ENV['IMAGES_REGISTRY_HOST'] || ''

def extract_images(images = nil)
  result = CachesManager.snapshot.images(attestations: CachesManager.attestations?)
  images ? images.merge(result) : result
end

def extract_image_with_tags(path)
  name = File.expand_path(path).delete_prefix(File.join($base_path, 'repositories') + '/')
  CachesManager.snapshot.image(CachesManager.runtime.storage.repository(name), attestations: CachesManager.attestations?)
end

def extract_tag(path)
  path = CachesManager.runtime.storage.safe_path(path)
  relative = path.delete_prefix(File.join($base_path, 'repositories') + '/')
  repository, tag = relative.split('/_manifests/tags/', 2)
  CachesManager.snapshot.tag(repository, tag, attestations: CachesManager.attestations?)
end

def extract_index(sha) = CachesManager.snapshot.index(sha, attestations: CachesManager.attestations?)
def calculate_blobs_size(blobs) = CachesManager.snapshot.size(blobs)

def get_images_paths
  CachesManager.snapshot.scan[:repositories].values.map { |repo| repo[:path] }.to_set
end

def get_tags_paths(path)
  name = File.expand_path(path).delete_prefix(File.join($base_path, 'repositories') + '/')
  CachesManager.snapshot.scan[:repositories].fetch(name)[:tags].values.map { |tag| tag[:path] }
end

def get_referring_image_entries(sha)
  CachesManager.snapshot.referring_entries(sha, attestations: CachesManager.attestations?)
end

def find_node_by_sha256_in_hierarchy(sha, node)
  return node if node.sha256 == sha
  node.links.each do |link|
    found = find_node_by_sha256_in_hierarchy(sha, link[:node])
    return found if found
  end
  nil
end

def extract_tar_gz_structure(sha)
  TimeMeasurer.measure(:archive_listing) { CachesManager.runtime.archives.structure(sha) }
end

def extract_file_content_from_archive_by_path(sha, path)
  CachesManager.runtime.archives.content(sha, path)
end

def cleanup_old_temp_dirs = nil

def build_tree(images, tree)
  images.each do |image|
    current = tree
    image[:name].delete_prefix('/').split('/').each do |part|
      current[:total_images_amount] += 1
      current[:required_blobs].merge(image[:required_blobs])
      current[:problem_blobs].merge(image[:problem_blobs])
      current[:children][part] ||= {children: {}, image: {}, total_images_amount: 0, required_blobs: Set.new, problem_blobs: Set.new}
      current = current[:children][part]
    end
    current[:image] = image
    current[:required_blobs].merge(image[:required_blobs])
    current[:problem_blobs].merge(image[:problem_blobs])
  end
end

def flatten_tree(node, level = 0, parent = nil)
  node[:children].flat_map do |name, child|
    path = [parent, name].compact.join('/')
    [{name: path, level: level, image: child[:image], children_count: child[:total_images_amount],
      required_blobs: child[:required_blobs], problem_blobs: child[:problem_blobs]}] + flatten_tree(child, level + 1, path)
  end
end

def delete_index_soft(repo, tag, sha)
  CachesManager.runtime.maintenance.delete_images([[repo, tag, sha]])
  "Image #{repo}:#{tag}@sha256:#{sha} successfully deleted"
end

def delete_image_tag_soft(repo, tag, _conditions = [])
  CachesManager.runtime.maintenance.delete_tags([[repo, tag]])
  "Tag #{repo}:#{tag} successfully deleted"
end

def delete_image_tag(repo, tag, _conditions = [])
  CachesManager.runtime.maintenance.delete_tags([[repo, tag]], soft: false)
end

def get_required_blobs_for_image_tag(repo, tag)
  CachesManager.snapshot.tag(repo, tag, attestations: true)[:required_blobs]
end

def delete_index(repo, sha, _current)
  owner = CachesManager.snapshot.scan[:repositories].fetch(repo)[:tags].find { |_, info| info[:current] == sha || info[:indexes].include?(sha) }
  raise RegistryExplorer::InvalidInput, 'Manifest has no selected tag' unless owner
  CachesManager.runtime.maintenance.delete_images([[repo, owner.first, sha]], soft: false)
end

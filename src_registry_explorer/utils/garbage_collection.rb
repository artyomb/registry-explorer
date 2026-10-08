require_relative 'file_utils'

def images_with_policy(policy, images = Set.new)
  snapshot = CachesManager.snapshot
  snapshot.scan[:repositories].each do |repo, _data|
    tags = snapshot.scan[:repositories][repo][:tags].keys.map do |name|
      snapshot.tag_for_policy(repo, name, policy, attestations: CachesManager.attestations?)
    end.to_set
    required = tags.reduce(Set.new) { |set, tag| set | tag[:required_blobs] }
    problems = tags.reduce(Set.new) { |set, tag| set | tag[:problem_blobs] }
    images << {name: "/#{repo}", tags: tags, required_blobs: required, problem_blobs: problems, total_size: snapshot.size(required)}
  end
  images
end

def get_images_structure_where_indexes_without_revisions(images = Set.new) = images_with_policy(:unlinked, images)
def get_images_structure_tags_wth_only_current(images = Set.new) = images_with_policy(:current, images)

def extract_tag_with_unlinked_indexes(path)
  relative = path.delete_prefix(File.join($base_path, 'repositories') + '/')
  repo, tag = relative.split('/_manifests/tags/', 2)
  CachesManager.snapshot.tag_for_policy(repo, tag, :unlinked, attestations: CachesManager.attestations?)
end

def get_all_revisions_set(*sets) = sets.reduce(Set.new, :|)

def get_images_structure_affected_by_gc(images = Set.new, required_blobs)
  snapshot = CachesManager.snapshot
  images_with_policy(:unlinked).each do |image|
    info = snapshot.scan[:repositories].fetch(image[:name].delete_prefix('/'))
    images << image.merge(layers: info[:layers] - required_blobs, revisions: info[:revisions] - required_blobs)
  end
  images
end

def perform_gc(blobs, discard_history: false)
  counts = CachesManager.runtime.maintenance.collect(blobs, discard_history: discard_history)
  message = "Garbage collection completed successfully: #{counts[:blobs]} blobs, #{counts[:layers]} layers, #{counts[:revisions]} revisions, #{counts[:indexes]} indexes removed; #{counts[:skipped]} protected or unavailable candidates skipped"
  [200, maintenance_message(message, counts)]
end

def maintenance_message(message, counts)
  return message unless counts[:attestation_warnings].to_i.positive?
  "#{message}. Warning: #{counts[:attestation_warnings]} missing or invalid attestation blobs were ignored; existing image data remains protected"
end

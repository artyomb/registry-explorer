require_relative 'file_utils'

def load_tree
  TimeMeasurer.measure(:load_tree) do
    snapshot = CachesManager.snapshot
    mode = CachesManager.attestations?
    [snapshot.tree(attestations: mode), snapshot.images(attestations: mode),
     snapshot.problem_blobs(attestations: mode), snapshot.required_blobs(attestations: mode)]
  end
end

def load_image_tree(path)
  image = extract_image_with_tags(path)
  tree = {children: {}, image: {}, total_images_amount: 0, required_blobs: Set.new, problem_blobs: Set.new}
  build_tree([image], tree)
  [flatten_tree(tree), [image], image[:problem_blobs], image[:required_blobs]]
end

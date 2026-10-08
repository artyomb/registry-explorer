require_relative 'manifest_graph'

module RegistryExplorer
  class Snapshot
    attr_reader :scan, :graph, :stats, :signature, :created_at

    def initialize(scan, graph, stats, signature, views: nil)
      @scan, @graph, @signature = scan, graph, signature
      @created_at = Time.now.freeze
      @views = views || RegistryExplorer.measure(stats, :build_views) do
        [true, false].to_h { |mode| [mode, build_view(mode)] }
      end
      RegistryExplorer.freeze_data(scan)
      @stats = stats.dup.freeze
      freeze
    end

    def with_stats(stats) = self.class.new(scan, graph, stats, signature, views: @views)
    def images(attestations: true) = @views[attestations][:images]
    def tree(attestations: true) = @views[attestations][:tree]
    def required_blobs(attestations: true) = @views[attestations][:required]
    def problem_blobs(attestations: true) = @views[attestations][:problems]
    def referring_entries(sha, attestations: true) = @views[attestations][:referring].fetch(sha, [])
    def image(repo, attestations: true) = @views[attestations][:by_name].fetch(repo.delete_prefix('/'))
    def tag(repo, name, attestations: true) = @views[attestations][:tags].fetch([repo.delete_prefix('/'), name])
    def size(blobs) = blobs.sum { |sha| scan[:inventory].dig(sha, :size) || 0 }

    def index(sha, attestations: true)
      node = graph.node(sha, attestations: attestations, declared_size: scan[:inventory].dig(sha, :size))
      metadata = graph.metadata(sha)
      metadata = metadata.merge(size: node.get_effective_size).freeze if metadata && node.get_problem_blobs.empty?
      {path: ['Image'].freeze, node: node, build_info: metadata}.freeze
    end

    def roots(discard_history: false)
      scan[:repositories].values.flat_map do |repo|
        repo[:tags].values.flat_map do |tag|
          [tag[:current]].compact + (discard_history ? [] : tag[:linked].to_a)
        end
      end.to_set
    end

    def protected_blobs(discard_history: false, strict: true, warnings: nil)
      raise UnsafeOperation, 'Registry metadata contains invalid or missing links; repair them before maintenance' if strict && !scan[:errors].empty?
      linked = scan[:repositories].values.reduce(Set.new) { |set, repo| set | repo[:linked] }
      graph.protect(roots(discard_history: discard_history), linked, strict: strict, warnings: warnings)
    end

    def tag_for_policy(repo, name, policy, attestations: true)
      info = scan[:repositories].fetch(repo)[:tags].fetch(name)
      digests = case policy
                when :current then [info[:current]].compact
                when :unlinked then (info[:indexes] - scan[:repositories][repo][:linked]).to_a
                else [info[:current]].compact + info[:linked].to_a
                end
      make_tag(name, info, digests, attestations)
    end

    private

    def build_view(mode)
      by_name, tags = {}, {}
      scan[:repositories].each do |name, repo|
        extracted = repo[:tags].map do |tag_name, info|
          current = info[:current] || ('0' * 64)
          tag = make_tag(tag_name, info.merge(current: current), ([current] + info[:linked].to_a), mode)
          tags[[name, tag_name]] = tag
          tag
        end.to_set
        next if extracted.empty?
        required = extracted.reduce(Set.new) { |set, tag| set | tag[:required_blobs] }
        problems = extracted.reduce(Set.new) { |set, tag| set | tag[:problem_blobs] }
        by_name[name] = {name: "/#{name}", tags: extracted, total_size: size(required),
                         required_blobs: required, problem_blobs: problems}
      end
      images = by_name.values.to_set
      referring = {}
      images.each do |image|
        image[:tags].each do |tag|
          tag[:index_Nodes].each do |entry|
            owner = {image_name: image[:name], tag_name: tag[:name], index_node: entry[:node]}
            entry[:node].get_included_blobs.each { |sha| (referring[sha] ||= []) << owner }
          end
        end
      end
      required = images.reduce(Set.new) { |set, img| set | img[:required_blobs] }
      problems = images.reduce(Set.new) { |set, img| set | img[:problem_blobs] }
      RegistryExplorer.freeze_data({images: images, by_name: by_name, tags: tags, required: required,
                                    problems: problems, referring: referring, tree: build_tree(images)})
    end

    def make_tag(name, info, digests, mode)
      entries = digests.uniq.map { |sha| index(sha, attestations: mode) }
      current, history = entries.partition { |entry| entry[:node].sha256 == info[:current] }
      good, problems = history.partition { |entry| entry[:node].get_problem_blobs.empty? }
      entries = current + good.sort_by { |entry| entry[:node].created_at || '-' }.reverse + problems
      required = entries.reduce(Set.new) { |set, entry| set | entry[:node].get_included_blobs }
      broken = entries.reduce(Set.new) { |set, entry| set | entry[:node].get_problem_blobs }
      RegistryExplorer.freeze_data({name: name, index_Nodes: entries, current_index_sha256: info[:current],
                                    required_blobs: required, problem_blobs: broken, size: size(required)})
    end

    def build_tree(images)
      root = {children: {}, image: {}, total_images_amount: 0, required_blobs: Set.new, problem_blobs: Set.new}
      images.each do |image|
        current = root
        image[:name].delete_prefix('/').split('/').each do |part|
          current[:total_images_amount] += 1
          current[:required_blobs].merge(image[:required_blobs])
          current[:problem_blobs].merge(image[:problem_blobs])
          current[:children][part] ||= {children: {}, image: {}, total_images_amount: 0,
                                       required_blobs: Set.new, problem_blobs: Set.new}
          current = current[:children][part]
        end
        current[:image] = image
        current[:required_blobs].merge(image[:required_blobs])
        current[:problem_blobs].merge(image[:problem_blobs])
      end
      flatten(root)
    end

    def flatten(node, depth = 0, parent = nil)
      node[:children].flat_map do |name, child|
        path = [parent, name].compact.join('/')
        [{name: path, level: depth, image: child[:image], children_count: child[:total_images_amount],
          required_blobs: child[:required_blobs], problem_blobs: child[:problem_blobs]}] + flatten(child, depth + 1, path)
      end
    end
  end
end

require_relative '../config'
require 'stack-service-base'
require_relative '../backend/runtime'
require_relative '../spec/support/registry_fixture'
include RegistryFixture

sizes = ARGV.empty? ? [50, 500, 1000] : ARGV.map { |arg| Integer(arg) }
results = sizes.map do |amount|
  Dir.mktmpdir('registry-scaling-') do |root|
    layer = blob(root, 'shared opaque layer')
    amount.times do |i|
      images = 3.times.map { |j| image(root, layer: layer, created: (Time.utc(2025, 1, 1) + i * 3 + j).iso8601) }
      tag(root, "apps/group#{i % 10}", "tag#{i}", images.last, history: images.first(2))
    end
    service = runtime(root)
    begin
      cold = service.refresh
      warm = Array.new(5) { service.refresh.stats[:refresh_total_ms] }.sort
      raise 'Lost history' unless cold.images.sum { |img| img[:tags].sum { |tag| tag[:index_Nodes].size } } == amount * 3
      raise 'Invalid graph' unless cold.problem_blobs.empty?
      {tags: amount, stored_blobs: cold.scan[:inventory].size, cold_ms: cold.stats[:refresh_total_ms],
       unchanged_p50_ms: warm[2], unchanged_p95_ms: warm.last, json_parsed: cold.stats[:json_parsed]}
    ensure
      service.stop
    end
  end
end
puts JSON.pretty_generate(results)

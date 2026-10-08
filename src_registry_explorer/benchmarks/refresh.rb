require 'tmpdir'
require_relative '../config'
require 'stack-service-base'
require_relative '../backend/runtime'

root = ARGV.fetch(0) { abort 'Usage: bundle exec ruby benchmarks/refresh.rb /path/to/docker/registry/v2 [iterations]' }
iterations = Integer(ARGV.fetch(1, '10'))
abort 'Iterations must be positive' unless iterations.positive?
runtime = RegistryExplorer::Runtime.new(root: root, read_only: true, auto_refresh: false,
                                        lock_path: File.join(Dir.tmpdir, "registry-benchmark-#{Process.pid}.lock"))

def measure_sample
  allocations = GC.stat(:total_allocated_objects)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  snapshot = yield
  {ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2),
   allocations: GC.stat(:total_allocated_objects) - allocations, phases: snapshot.stats}
end

def summarize(samples)
  times = samples.map { |sample| sample[:ms] }.sort
  {p50_ms: times[(times.length * 0.5).ceil - 1], p95_ms: times[(times.length * 0.95).ceil - 1],
   samples: samples}
end

begin
  cold = measure_sample { runtime.refresh }
  full = Array.new(iterations) { measure_sample { runtime.refresh } }
  browse = Array.new(iterations) { measure_sample { runtime.browse } }
  snapshot = runtime.manager.last_snapshot
  rss = File.file?('/proc/self/status') ? File.readlines('/proc/self/status').find { |line| line.start_with?('VmRSS:') }&.strip : nil
  puts JSON.pretty_generate({ruby: RUBY_DESCRIPTION, cold: cold, full: summarize(full), browse: summarize(browse),
                             repositories: snapshot.images.size, required_with_attestations: snapshot.required_blobs.size,
                             required_without_attestations: snapshot.required_blobs(attestations: false).size,
                             problems: snapshot.problem_blobs.size, rss: rss})
ensure
  runtime.stop
end

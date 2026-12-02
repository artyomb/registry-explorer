require 'tmpdir'
require_relative '../support/registry_fixture'

extend RegistryFixture
root = Dir.mktmpdir('registry-search-browser-')
ENV['REGISTRY_ROOT'] = root
ENV['READ_ONLY_MODE'] = 'true'
ENV['CACHE_AUTO_REFRESH'] = 'false'
ENV['REGISTRY_AUTO_CLEANUP'] = ''
ENV['OTEL_EXPORTER_OTLP_ENDPOINT'] = ''
ENV['CONSOLE_LEVEL'] = 'error'
versions = (0..3).map { |i| image(root, created: "2025-01-0#{i + 1}T00:00:00Z") }
1020.times do |i|
  repo = format('apps/team%02d/service%04d', i % 20, i)
  repo = 'apps/team00' if i.zero?
  ['release', format('build-%04d', i)].each_with_index do |name, j|
    name = 'Release-Candidate' if i.zero? && j.zero?
    history = i < 24 ? versions[0..2] : versions[0..1]
    tag(root, repo, name, versions.last, history: history)
  end
end
at_exit { FileUtils.remove_entry(root) if File.directory?(root) }

require_relative '../../config'
require 'stack-service-base'
require_relative '../../sinatra/sinatra_server'

StackServiceBase.rack_setup(self)
use RegistryExplorer::RequestContext
run RegistryExplorerFront

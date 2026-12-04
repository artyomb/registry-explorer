ENV['RACK_ENV'] = 'test'
ENV['PERFORMANCE'] = 'true'
ENV['CONSOLE_LEVEL'] = 'error'
ENV['OTEL_EXPORTER_OTLP_ENDPOINT'] = ''
ENV['PROMETHEUS_METRICS_EXPORT'] = 'false'
ENV['CACHE_AUTO_REFRESH'] = 'false'
ENV['REGISTRY_AUTO_CLEANUP'] = ''
ENV['REGISTRY_ACCESS_ENABLED'] = 'false'
ENV.delete('REGISTRY_ACCESS_TOKEN')

require 'simplecov'
SimpleCov.start do
  skip '/spec/'
end
require 'rspec-benchmark'
require 'rack/test'
require 'async'
require 'tmpdir'
require_relative '../config'
require 'stack-service-base'
require_relative 'support/registry_fixture'

RSpec.configure do |config|
  config.include RegistryFixture
  config.include RSpec::Benchmark::Matchers
end

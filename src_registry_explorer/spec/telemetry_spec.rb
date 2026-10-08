require 'open3'
require 'rbconfig'
require_relative '../backend/support'

RSpec.describe 'Telemetry boundaries' do
  it 'executes business logic with telemetry disabled' do
    stats = {}
    expect(RegistryExplorer.measure(stats, :disabled_smoke) { :completed }).to eq(:completed)
    expect(stats[:disabled_smoke_ms]).to be_a(Numeric)
  end

  it 'refreshes and shuts down with tracing enabled and an unavailable collector' do
    Dir.mktmpdir('registry-telemetry-') do |root|
      tag(root, 'app', 'main', image(root))
      script = <<~RUBY
        require_relative 'config'
        require 'stack-service-base'
        require_relative 'backend/runtime'
        otel_initialize
        runtime = RegistryExplorer::Runtime.new(root: ARGV.fetch(0), auto_refresh: false)
        snapshot = otl_span('smoke.request') { runtime.refresh }
        raise 'Lost business logic' unless snapshot.images.size == 1 && snapshot.problem_blobs.empty?
        runtime.stop
        puts 'TELEMETRY_REFRESH_OK'
      RUBY
      output, error, status = Open3.capture3({'OTEL_EXPORTER_OTLP_ENDPOINT' => 'http://127.0.0.1:9',
                                             'OTEL_EXPORTER_OTLP_TIMEOUT' => '0.2', 'OTEL_BSP_EXPORT_TIMEOUT' => '200', 'OTEL_BLRP_EXPORT_TIMEOUT' => '200',
                                             'CONSOLE_LEVEL' => 'error', 'OTEL_LOG_LEVEL' => 'error'},
                                            RbConfig.ruby, '-e', script, root, chdir: File.expand_path('..', __dir__))
      expect(status.success?).to be(true), "Telemetry smoke failed: #{output}\n#{error}"
      expect(output).to include('OTEL_ENABLED: true', 'TELEMETRY_REFRESH_OK')
    end
  end
end

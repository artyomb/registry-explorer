require 'open3'
require 'socket'
require 'timeout'
require 'faraday'

RSpec.describe 'Native registry access notifications', :registry_integration do
  [['3.1.2', true, true], ['3.1.2', true, false], ['3.0.0', true, false],
   ['2.8.3', true, true], ['2.8.3', true, false], ['2.8.3', false, true]].each do |version, notifications, authenticated|
    it "handles Registry #{version} with notifications #{notifications ? 'enabled' : 'disabled'} and authentication #{authenticated ? 'enabled' : 'disabled'}" do
      skip 'Set REGISTRY_ACCESS_INTEGRATION=true to start disposable registry containers and a callback server' unless ENV['REGISTRY_ACCESS_INTEGRATION'] == 'true'
      Dir.mktmpdir('registry-explorer-access-integration-') do |root|
        registry_root = File.join(root, 'data/docker/registry/v2')
        sha = image(registry_root)
        tag(registry_root, 'test/app', 'main', sha)
        token = authenticated ? 'integration-access-token-01234567890123456789' : ''
        port = TCPServer.open('0.0.0.0', 0) { |server| server.addr[1] }
        name = "registry-access-test-#{Process.pid}-#{version.delete('.')}-#{notifications}-#{authenticated}"
        callback = "http://host.docker.internal:#{port}/registry-events"
        endpoint = [{name: 'explorer', url: callback, timeout: '1s', threshold: 5, backoff: '1s'}]
        endpoint.first[:headers] = {Authorization: ["Bearer #{token}"]} if authenticated
        env = {'REGISTRY_ROOT' => registry_root, 'REGISTRY_ACCESS_TOKEN' => token,
               'REGISTRY_ACCESS_DB_PATH' => File.join(root, 'access.sqlite3'), 'READ_ONLY_MODE' => 'true',
               'REGISTRY_AUTO_CLEANUP' => '', 'CACHE_AUTO_REFRESH' => 'false', 'OTEL_EXPORTER_OTLP_ENDPOINT' => '',
               'CONSOLE_LEVEL' => 'error', 'RACK_ENV' => 'production'}
        pid = Process.spawn(env, 'bundle', '_4.0.22_', 'exec', 'rackup', '-s', 'falcon', '-o', '0.0.0.0', '-p', port.to_s,
                            chdir: File.expand_path('../..', __dir__), out: File.join(root, 'callback.log'), err: [:child, :out])
        begin
          ui = Faraday.new(url: "http://127.0.0.1:#{port}") { |http| http.options.timeout = 3; http.adapter :net_http }
          wait_until { ui.get('/registry-access-status').status == 200 }
          args = ['docker', 'run', '-d', '--name', name, '--user', "#{Process.uid}:#{Process.gid}",
                  '--add-host', 'host.docker.internal:host-gateway', '-p', '127.0.0.1::5000',
                  '--mount', "type=bind,source=#{root}/data,target=/var/lib/registry",
                  '-e', 'REGISTRY_LOG_LEVEL=warn', '-e', 'OTEL_TRACES_EXPORTER=none',
                  '-e', "REGISTRY_NOTIFICATIONS_ENDPOINTS=#{JSON.generate(notifications ? endpoint : [])}", "registry:#{version}"]
          output, error, status = Open3.capture3(*args)
          expect(status.success?).to eq(true), "#{output} #{error}"
          ports, = Open3.capture3('docker', 'inspect', '--format', '{{json .NetworkSettings.Ports}}', name)
          api_port = JSON.parse(ports).fetch('5000/tcp').first.fetch('HostPort')
          registry = Faraday.new(url: "http://127.0.0.1:#{api_port}") { |http| http.options.timeout = 3; http.adapter :net_http }
          wait_until { registry.get('/v2/').status == 200 }
          response = registry.get('/v2/test/app/manifests/main') do |request|
            request.headers['Accept'] = 'application/vnd.oci.image.manifest.v1+json'
            request.headers['X-Forwarded-For'] = '198.51.100.27'
          end
          expect(response.status).to eq(200)
          if notifications
            wait_until { JSON.parse(ui.get('/registry-access-status').body)['status'] == 'available' }
            data = JSON.parse(ui.get('/blobs-exploring-data').body)
            observed = JSON.parse(data.fetch('source_blobs')).find { |entry| entry['sha256'] == sha }.fetch('last_access')
            expect(observed).to include('ip' => '198.51.100.27', 'kind' => 'manifest', 'method' => 'GET')
            expect(ui.get('/').body).to include('198.51.100.27', 'data-access-state="observed"')
            head = registry.head('/v2/test/app/manifests/main') do |request|
              request.headers['Accept'] = 'application/vnd.oci.image.manifest.v1+json'
              request.headers['X-Forwarded-For'] = '2001:db8::27'
            end
            expect(head.status).to eq(200)
            wait_until do
              state = JSON.parse(ui.get('/blobs-exploring-data').body)
              access = JSON.parse(state.fetch('source_blobs')).find { |entry| entry['sha256'] == sha }.fetch('last_access')
              access['method'] == 'HEAD' && access['ip'] == '2001:db8::27'
            end
            layer = JSON.parse(response.body).fetch('layers').first.fetch('digest').delete_prefix('sha256:')
            link(File.join(registry_root, 'repositories/test/app/_layers/sha256', layer, 'link'), layer)
            expect(registry.get("/v2/test/app/blobs/sha256:#{layer}").status).to eq(200)
            wait_until do
              state = JSON.parse(ui.get('/blobs-exploring-data').body)
              access = JSON.parse(state.fetch('source_blobs')).find { |entry| entry['sha256'] == layer }.fetch('last_access')
              access && access['kind'] == 'blob' && access['method'] == 'GET'
            end
          else
            expect(JSON.parse(ui.get('/registry-access-status').body)['status']).to eq('unverified')
            html = ui.get('/').body
            expect(html).to include('Not verified')
            expect(html).not_to include('No observed access')
          end
        ensure
          Open3.capture3('docker', 'rm', '-f', name)
          begin
            Process.kill('TERM', pid)
            Timeout.timeout(10) { Process.wait(pid) }
          rescue Timeout::Error
            Process.kill('KILL', pid)
            Process.wait(pid)
          rescue Errno::ESRCH, Errno::ECHILD
            nil
          end
        end
      end
    end
  end

  def wait_until
    Timeout.timeout(20) do
      loop do
        begin
          return if yield
        rescue Faraday::Error
          nil
        end
        sleep 0.1
      end
    end
  end
end

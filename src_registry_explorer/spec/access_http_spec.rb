require_relative '../sinatra/sinatra_server'

RSpec.describe 'Registry access notification and UI contracts' do
  include Rack::Test::Methods

  around do |example|
    Dir.mktmpdir('registry-access-http-') do |root|
      @root, @token = root, 'test-access-token-012345678901234567890'
      @runtime = RegistryExplorer::Runtime.new(root: root, read_only: true, auto_refresh: false,
                                               access_token: @token, access_db_path: File.join(root, 'activity.sqlite3'))
      @live = image(root)
      tag(root, 'nested/app', 'main', @live)
      @old_base, @old_mode = $base_path, $read_only_mode
      $base_path, $read_only_mode = root, true
      begin
        example.run
      ensure
        @runtime.stop
        $base_path, $read_only_mode = @old_base, @old_mode
      end
    end
  end

  def app
    runtime = @runtime
    Rack::Builder.new do
      StackServiceBase.rack_setup(self)
      run RegistryExplorer::RequestContext.new(RegistryExplorerFront, runtime: runtime)
    end
  end

  def notification(action: 'pull', ip: '192.0.2.44:3412')
    {'events' => [{'action' => action, 'timestamp' => Time.now.utc.iso8601(6),
                   'target' => {'repository' => 'nested/app', 'digest' => "sha256:#{@live}", 'tag' => 'main',
                                'mediaType' => 'application/vnd.oci.image.manifest.v1+json'},
                   'request' => {'method' => action == 'pull' ? 'GET' : 'PUT', 'addr' => ip}}]}
  end

  def deliver(body = notification, token: @token, type: 'application/vnd.docker.distribution.events.v2+json')
    headers = {'CONTENT_TYPE' => type, 'HTTP_HOST' => 'localhost'}
    headers['HTTP_AUTHORIZATION'] = "Bearer #{token}" unless token.nil?
    post '/registry-events', body.is_a?(String) ? body : JSON.generate(body),
         headers
  end

  def read(path) = get(path, {}, {'HTTP_HOST' => 'localhost'})

  it 'accepts authenticated notifications in read-only mode without scanning or invalidating registry caches' do
    expect(@runtime.manager).not_to receive(:refresh)
    expect(@runtime.manager).not_to receive(:invalidate)
    deliver
    expect(last_response.status).to eq(202)
    expect(JSON.parse(last_response.body)).to include('accepted' => 1)
    expect(last_response.headers).not_to have_key('set-cookie')
    read('/registry-access-status')
    expect(JSON.parse(last_response.body)).to include('status' => 'available')
    expect(last_response.body).not_to include(@token, @root)
  end

  [nil, ''].each do |token|
    it "accepts tokenless notifications with #{token.nil? ? 'an absent' : 'an empty'} token and updates access information in the UI" do
      allow(RegistryExplorer).to receive(:log).and_call_original
      anonymous = RegistryExplorer::AccessHistory.new(@runtime.storage, token: token, path: @runtime.access_history.path)
      expect(RegistryExplorer).to have_received(:log).with('Unauthenticated registry access notifications enabled',
                                                         {warning: 'Restrict /registry-events to trusted senders'}, level: :warn)
      allow(@runtime).to receive(:access_history).and_return(anonymous)
      allow(@runtime.manager).to receive(:refresh).and_call_original
      allow(@runtime.manager).to receive(:invalidate).and_call_original
      read('/registry-access-status')
      expect(JSON.parse(last_response.body)).to include('status' => 'unverified')
      types = %w[application/json application/vnd.docker.distribution.events.v1+json application/vnd.docker.distribution.events.v2+json]
      types.each do |type|
        deliver(token: nil, type: type)
        expect(last_response.status).to eq(202)
        expect(JSON.parse(last_response.body)).to include('accepted' => 1)
        expect(last_response.headers).not_to have_key('set-cookie')
      end
      read('/registry-access-status')
      expect(JSON.parse(last_response.body)).to include('status' => 'available')
      expect(@runtime.manager).not_to have_received(:refresh)
      expect(@runtime.manager).not_to have_received(:invalidate)
      read('/')
      expect(last_response.body).to include('data-access-state="observed"', '192.0.2.44')
      expect(@runtime.read_only).to eq(true)
    end
  end

  it 'keeps payload validation, request limits and retryable storage errors in tokenless mode' do
    anonymous = RegistryExplorer::AccessHistory.new(@runtime.storage, path: @runtime.access_history.path)
    allow(@runtime).to receive(:access_history).and_return(anonymous)
    deliver(type: 'text/plain', token: nil)
    expect(last_response.status).to eq(415)
    ['{', '', 'null', {'events' => {}}, {'events' => Array.new(1001) { {}}}].each do |body|
      deliver(body, token: nil)
      expect(last_response.status).to eq(400)
    end
    deliver('x' * (RegistryExplorer::AccessHistory::MAX_BODY + 1), token: nil)
    expect(last_response.status).to eq(413)
    expect(anonymous.snapshot.status).to eq('unverified')
    File.binwrite(anonymous.path, 'corrupt')
    deliver(token: nil)
    expect(last_response.status).to eq(503)
  end

  it 'distinguishes unavailable, unverified, verified without observations and observed information in the UI' do
    collector = @runtime.access_history
    allow(@runtime).to receive(:access_history).and_return(RegistryExplorer::AccessHistory.new(@runtime.storage, enabled: false))
    read('/')
    expect(last_response.body).to include('data-access-state="unavailable"', 'Unavailable')
    expect(last_response.body).not_to include('No observed access')
    deliver
    expect(last_response.status).to eq(503)
    allow(@runtime).to receive(:access_history).and_return(collector)
    read('/')
    expect(last_response.body).to include('data-access-state="unverified"', 'Not verified')
    expect(last_response.body).not_to include('No observed access')
    other_access = notification
    other_access['events'].first['target']['digest'] = "sha256:#{'f' * 64}"
    other_access['events'].first['target']['tag'] = 'other'
    deliver(other_access)
    read('/')
    expect(last_response.body).to include('data-access-state="available"', 'No observed access')
    deliver
    read('/')
    expect(last_response.body).to include('data-access-state="observed"', '192.0.2.44', 'data-sort-accessed=')
  end

  it 'shows observations on repository, tag, image, digest and blob-data pages without changing cleanup policy' do
    deliver
    paths = ['/', '/image-exploring/nested/app', '/tag-exploring/nested/app/main',
             "/image-exploring/nested/app/main/sha256:#{@live}", "/json/#{@live}"]
    paths.each do |path|
      read(path)
      expect(last_response.status).to eq(200), "#{path}: #{last_response.body}"
      expect(last_response.body).to include('192.0.2.44', 'data-access-state="observed"')
    end
    read('/blobs-exploring-data')
    data = JSON.parse(last_response.body)
    expect(data.fetch('access_history').fetch('status')).to eq('available')
    live = JSON.parse(data.fetch('source_blobs')).find { |entry| entry['sha256'] == @live }
    expect(live.fetch('last_access').fetch('ip')).to eq('192.0.2.44')
    read('/garbage-collection-data?with_history=false')
    expect(JSON.parse(last_response.body).fetch('rows_in_table').last.fetch('last_access_html')).to include('192.0.2.44')
    expect(@runtime.read_only).to eq(true)
  end

  it 'uses the address in the authenticated registry event and handles missing IPs as partial information' do
    deliver(notification(ip: nil))
    read("/json/#{@live}")
    expect(last_response.body).to include('IP unavailable', 'data-access-state="observed"')
    expect(last_response.body).not_to include('Delivery not verified')
  end

  it 'rejects unauthorized, malformed, oversized and inappropriate requests without confirming delivery' do
    [nil, '', 'wrong'].each do |token|
      deliver(token: token)
      expect(last_response.status).to eq(401)
    end
    deliver(type: 'text/plain')
    expect(last_response.status).to eq(415)
    deliver('{')
    expect(last_response.status).to eq(400)
    deliver('')
    expect(last_response.status).to eq(400)
    deliver('null')
    expect(last_response.status).to eq(400)
    deliver({'events' => {}})
    expect(last_response.status).to eq(400)
    deliver('x' * (RegistryExplorer::AccessHistory::MAX_BODY + 1))
    expect(last_response.status).to eq(413)
    expect(@runtime.access_history.snapshot.status).to eq('unverified')
  end

  it 'acknowledges incompatible older payloads but does not mislabel their missing data as no activity' do
    deliver({'events' => [{'action' => 'pull'}]}, type: 'application/vnd.docker.distribution.events.v1+json')
    expect(last_response.status).to eq(202)
    read('/')
    expect(last_response.body).to include('Not verified', 'compatible access format')
    expect(last_response.body).not_to include('No observed access')
  end

  it 'keeps normal browsing available when telemetry storage is corrupt or inaccessible' do
    File.binwrite(@runtime.access_history.path, 'corrupt')
    read('/')
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('Access history storage is unavailable')
    deliver
    expect(last_response.status).to eq(503)
  end

  it 'escapes operator-provided unavailable reasons' do
    disabled = RegistryExplorer::AccessHistory.new(@runtime.storage, enabled: false, unavailable_reason: '<script>unsafe</script>')
    allow(@runtime).to receive(:access_history).and_return(disabled)
    read('/')
    expect(last_response.body).to include('&lt;script&gt;unsafe&lt;/script&gt;')
    expect(last_response.body).not_to include('<script>unsafe</script>')
  end
end

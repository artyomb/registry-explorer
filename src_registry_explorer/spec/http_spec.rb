require_relative '../sinatra/sinatra_server'

RSpec.describe 'HTTP contracts' do
  include Rack::Test::Methods
  around do |example|
    Dir.mktmpdir('registry-http-') do |root|
      @root = root
      @runtime = runtime(root)
      @live = image(root)
      tag(root, 'app', 'main', @live)
      @old_base, @old_read_only = $base_path, $read_only_mode
      $base_path, $read_only_mode = root, false
      begin
        example.run
      ensure
        @runtime.stop
        $base_path, $read_only_mode = @old_base, @old_read_only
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

  def request_json(method, path, data)
    public_send(method, path, JSON.generate(data), {'CONTENT_TYPE' => 'application/json', 'HTTP_HOST' => 'localhost'})
  end

  it 'serves all production browsing pages without changing their templates' do
    paths = ['/', '/index', '/image-exploring/app', '/tag-exploring/app/main',
             "/image-exploring/app/main/sha256:#{@live}", "/json/#{@live}",
             '/registry-healthcheck', '/revisions', '/blobs-exploring',
             '/garbage-collection?with_history=false', '/garbage-collection?with_history=true']
    paths.each do |path|
      get path, {}, {'HTTP_HOST' => 'localhost'}
      expect(last_response.status).to eq(200), "#{path}: #{last_response.body}"
      expect(last_response.body).to include('<html')
    end
  end

  it 'keeps the blob-data JSON shape expected by existing JavaScript' do
    get '/blobs-exploring-data', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.status).to eq(200)
    data = JSON.parse(last_response.body)
    expect(data.fetch('stored_blobs_amount')).to eq(3)
    expect(JSON.parse(data.fetch('source_blobs'))).to all(include('sha256', 'size', 'is_required', 'created_at'))
  end

  it 'returns the candidate list already requested by the existing GC page' do
    unused = blob(@root, 'unused')
    get '/garbage-collection-data?with_history=false', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.status).to eq(200)
    data = JSON.parse(last_response.body)
    expect(data.fetch('unused_blobs')).to eq([unused])
    expect(data.fetch('rows_in_table').first.fetch('image_name')).to eq('Total')
    request_json(:delete, '/perform-garbage-collection?with_history=false', {blobs: [@live, unused]})
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('1 blobs', '1 protected')
  end

  it 'does not leak temporary healthcheck attestation overrides into the session' do
    get '/get-in-session-attestations-exploring', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.body).to eq('false')
    get '/registry-healthcheck', {}, {'HTTP_HOST' => 'localhost'}
    get '/get-in-session-attestations-exploring', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.body).to eq('false')
    put '/set-in-session-attestations-exploring?new_value=true', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.status).to eq(200)
    get '/get-in-session-attestations-exploring', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.body).to eq('true')
  end

  it 'uses the built-in healthcheck without reading registry data' do
    expect(@runtime.manager).not_to receive(:refresh)
    get '/healthcheck', {}, {'HTTP_HOST' => 'localhost'}
    expect(last_response.status).to eq(200)
  end

  it 'reports malformed input instead of partially deleting data' do
    request_json(:delete, '/perform-garbage-collection', {blobs: ['../../outside']})
    expect(last_response.status).to eq(400)
    request_json(:delete, '/clean-up-tag', {images_with_tags: ['/app:main'], conditions: {at_least_to_retain_number: -1}})
    expect(last_response.status).to eq(400)
    expect(File).to exist(@runtime.storage.blob_path(@live))
  end

  it 'enforces read-only mode on every HTTP mutation' do
    allow(@runtime).to receive(:read_only).and_return(true)
    requests = [
      [:delete, '/delete-tag', {images_with_tags: ['app:main']}],
      [:delete, '/clean-up-tag', {images_with_tags: ['app:main'], conditions: {at_least_to_retain_number: 1}}],
      [:delete, '/delete-image', {path_tags_sha256: ["app:main@sha256:#{@live}"]}],
      [:delete, '/perform-garbage-collection', {blobs: [@live]}],
      [:post, '/tag-from-image', {path_to_image: 'app', old_tag: 'main', new_tag: 'copy', image_sha256: @live}]
    ]
    requests.each do |method, path, data|
      request_json(method, path, data)
      expect(last_response.status).to eq(403), "#{path}: #{last_response.body}"
    end
    expect(File).to exist(@runtime.storage.blob_path(@live))
  end
end

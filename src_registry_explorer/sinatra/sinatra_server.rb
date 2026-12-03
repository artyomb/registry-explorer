require 'sinatra/base'
require 'slim'
require 'rack/sassc'
require 'cgi'
require_relative '../utils/file_utils'
require_relative '../utils/garbage_collection'
require_relative '../utils/clean_up_utils'
require_relative '../utils/access_history_helpers'

class RegistryExplorerFront < Sinatra::Base
  use RegistryExplorer::RequestContext
  use Rack::SassC, css_location: "#{__dir__}/../public/css", scss_location: "#{__dir__}/../css",
      create_map_file: true, syntax: :sass, check: true
  set :root, File.expand_path('..', __dir__)
  set :show_exceptions, false
  enable :sessions

  before do
    if request.path_info == '/registry-events'
      env['rack.session.options'][:skip] = true if env['rack.session.options']
      next
    end
    TimeMeasurer.start_measurement
    session[:attestations_exploring] ||= false
    # Legacy templates may temporarily change this view copy, never the real session.
    RegistryExplorer::RequestContext.current.session = session.dup
  end

  helpers do
    include RegistryExplorer::AccessHistoryHelpers
    def payload
      data = JSON.parse(request.body.read, symbolize_names: true)
      raise RegistryExplorer::InvalidInput, 'Expected a JSON object' unless data.is_a?(Hash)
      data
    rescue JSON::ParserError
      raise RegistryExplorer::InvalidInput, 'Invalid JSON request'
    end

    def selection(data, key)
      list = data[key]
      raise RegistryExplorer::InvalidInput, "Expected an array in #{key}" unless list.is_a?(Array)
      list
    end

    def tag_selection(data)
      selection(data, :images_with_tags).map do |value|
        raise RegistryExplorer::InvalidInput, 'Invalid tag selection' unless value.is_a?(String)
        repo, separator, tag = value.rpartition(':')
        raise RegistryExplorer::InvalidInput, 'Expected repository:tag' if separator.empty?
        [repo, tag]
      end
    end

    def history_mode
      value = params.fetch('with_history', 'false')
      raise RegistryExplorer::InvalidInput, 'with_history must be true or false' unless %w[true false].include?(value)
      value == 'true'
    end
  end

  get('/') { slim :index }
  get('/index') { slim :index }

  get '/registry-access-status' do
    content_type :json
    access_status_data.to_json
  end

  post '/registry-events' do
    collector = CachesManager.runtime.access_history
    halt 503, 'Registry access collection is not configured' unless collector.enabled?
    unless collector.token.empty?
      expected = "Bearer #{collector.token}"
      supplied = request.env['HTTP_AUTHORIZATION'].to_s
      halt 401, 'Invalid notification credentials' unless Rack::Utils.secure_compare(expected, supplied)
    end
    halt 415, 'Expected JSON registry notifications' unless request.media_type.to_s.match?(%r{\Aapplication/(?:json|vnd\.docker\.distribution\.events\.v[12]\+json)\z})
    body = request.body.read(RegistryExplorer::AccessHistory::MAX_BODY + 1).to_s
    halt 413, 'Notification body is too large' if body.bytesize > RegistryExplorer::AccessHistory::MAX_BODY
    result = collector.receive(JSON.parse(body))
    RegistryExplorer.log('Registry access notifications processed', result, level: :debug)
    content_type :json
    [202, result.to_json]
  rescue JSON::ParserError
    raise RegistryExplorer::InvalidInput, 'Invalid JSON notification'
  rescue RegistryExplorer::UnsafeOperation => e
    halt 503, e.message
  end
  get('/tag-exploring/*') { slim :tag_exploring, locals: {full_tag_path: params[:splat].first || ''} }
  get '/image-exploring/*' do
    path = params[:splat].first || ''
    slim(path.include?('sha256:') ? :image_exploring : :image_with_tags_exploring, locals: {tag_image_path: path})
  end

  get '/blob-exploring/:sha256' do
    CachesManager.runtime.storage.digest(params[:sha256])
    content = begin
      CachesManager.json_blob_content(params[:sha256])
    rescue RegistryExplorer::InvalidInput, Errno::ENOENT
      nil
    end
    redirect "/#{content ? 'json' : 'tar-gz'}/#{params[:sha256]}"
  end
  get('/json/:sha256') { slim :json }
  get('/tar-gz/:sha256') { slim :targz }
  get('/blobs-exploring') { slim :blobs_exploring }
  get('/registry-healthcheck') { slim :registry_healthcheck }
  get '/revisions' do
    CachesManager.execute_refresh_pipeline
    slim :revisions
  end

  get '/file-in-archive/*' do
    sha, path = params[:splat].first.split('/$path/', 2)
    content = extract_file_content_from_archive_by_path(sha, path)
    extension = CGI.escapeHTML(File.extname(path).delete_prefix('.'))
    "<code class='language-#{extension}'>#{CGI.escapeHTML(content)}</code>"
  end

  get('/get-in-session-attestations-exploring') { session[:attestations_exploring].to_s }
  put '/set-in-session-attestations-exploring' do
    raise RegistryExplorer::InvalidInput, 'new_value must be true or false' unless %w[true false].include?(params[:new_value])
    session[:attestations_exploring] = params[:new_value] == 'true'
    [200, 'OK']
  end

  delete '/delete-image' do
    items = selection(payload, :path_tags_sha256).map do |value|
      raise RegistryExplorer::InvalidInput, 'Invalid image selection' unless value.is_a?(String)
      owner, separator, sha = value.partition('@sha256:')
      repo, colon, tag = owner.rpartition(':')
      raise RegistryExplorer::InvalidInput, 'Expected repository:tag@sha256:digest' if separator.empty? || colon.empty?
      [repo, tag, sha]
    end
    counts = CachesManager.runtime.maintenance.delete_images(items, soft: params[:soft] != 'false')
    [200, maintenance_message("Deleted #{items.uniq.size} images", counts)]
  end

  delete '/delete-tag' do
    items = tag_selection(payload)
    counts = CachesManager.runtime.maintenance.delete_tags(items, soft: params[:soft] != 'false')
    [200, maintenance_message("Deleting #{items.uniq.size} tags is successful. 0 exceptions raised", counts)]
  end

  delete '/clean-up-tag' do
    data = payload
    items = tag_selection(data)
    counts = CachesManager.runtime.maintenance.clean_tags(items, data[:conditions])
    [200, maintenance_message("Cleaning up #{items.uniq.size} tags is successful. 0 exceptions raised", counts)]
  end

  post '/tag-from-image' do
    data = payload
    CachesManager.runtime.maintenance.retag(data[:path_to_image], data[:old_tag], data[:new_tag], data[:image_sha256])
    [200, 'Tag created successfully']
  end

  get '/garbage-collection' do
    slim(history_mode ? :garbage_collection_with_history : :garbage_collection)
  end

  get '/garbage-collection-data' do
    discard = history_mode
    snapshot = CachesManager.execute_refresh_pipeline
    required = snapshot.protected_blobs(discard_history: discard)
    unused = snapshot.scan[:inventory].keys.to_set - required
    rows = snapshot.scan[:repositories].map do |name, repo|
      unlinked = repo[:tags].values.sum { |tag| (tag[:indexes] - repo[:linked] - Set[tag[:current]]).size }
      {image_name: "/#{name}", unreferenced_indexes: unlinked,
       unused_revision: (repo[:revisions] - required).size, unused_layers: (repo[:layers] - required).size,
       last_access_html: access_html(registry_access.repository(name, descendants: false))}
    end
    total = {image_name: 'Total'}
    %i[unreferenced_indexes unused_revision unused_layers].each { |key| total[key] = rows.sum { |row| row[key] } }
    content_type :json
    {stored_blobs_amount: snapshot.scan[:inventory].size, stored_blobs_size: represent_size(snapshot.size(snapshot.scan[:inventory].keys)),
     unused_blobs_amount: unused.size, unused_blobs_size: represent_size(snapshot.size(unused)),
     unused_blobs: unused.to_a, rows_in_table: [total] + rows}.to_json
  end

  delete '/perform-garbage-collection' do
    perform_gc(selection(payload, :blobs), discard_history: history_mode)
  end

  get '/blobs-exploring-data' do
    snapshot = CachesManager.execute_refresh_pipeline
    required = snapshot.required_blobs(attestations: true)
    stored = snapshot.scan[:inventory].keys.to_set
    unused = stored - required
    sources = snapshot.scan[:inventory].map do |sha, info|
      {sha256: sha, size: info[:size], is_required: required.include?(sha), created_at: info[:modified],
       last_access: registry_access.digest(sha)}
    end
    content_type :json
    {stored_blobs_amount: stored.size, stored_blobs_size: represent_size(snapshot.size(stored)),
     required_blobs_amount: required.size, required_blobs_size: represent_size(snapshot.size(required)),
     unused_blobs_amount: unused.size, unused_blobs_size: represent_size(snapshot.size(unused)),
     source_blobs: sources.to_json, access_history: access_status_data}.to_json
  end

  def self.get_session = RegistryExplorer::RequestContext.current&.session

  error RegistryExplorer::InvalidInput do
    status 400
    content_type :text
    env['sinatra.error'].message
  end
  error RegistryExplorer::ReadOnlyError do
    status 403
    content_type :text
    env['sinatra.error'].message
  end
  error RegistryExplorer::UnsafeOperation do
    status 409
    content_type :text
    env['sinatra.error'].message
  end
  error Errno::ENOENT, KeyError do
    status 404
    content_type :text
    'Requested registry data was not found'
  end
  error do
    error = env['sinatra.error']
    RegistryExplorer.log('Request failed', {error: error.message, type: error.class.name}, level: :error)
    status 500
    content_type :text
    'Registry operation failed. See service logs for details.'
  end
end

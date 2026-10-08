require 'faraday'
require 'faraday/retry'
require 'faraday/net_http_persistent'
require_relative 'support'

module RegistryExplorer
  class RegistryClient
    def initialize(url)
      uri = URI(url)
      raise InvalidInput, 'Registry URL must use HTTP or HTTPS' unless %w[http https].include?(uri.scheme) && uri.host
      @connection = Faraday.new(url: url) do |http|
        http.options.timeout = 15
        http.options.open_timeout = 10
        http.request :retry, max: 2, interval: 0.2, backoff_factor: 2, methods: [:get, :head]
        http.adapter :net_http_persistent, pool_size: 10 do |persistent|
          persistent.idle_timeout = 60
        end
      end
    end

    def close = @connection.close

    def delete_manifest(repo, sha, type)
      response = @connection.delete("/v2/#{repo}/manifests/sha256:#{sha}") { |request| request.headers['Accept'] = type }
      raise UnsafeOperation, "Registry rejected manifest deletion (HTTP #{response.status})" unless response.success?
      response
    rescue Faraday::Error => e
      raise UnsafeOperation, "Registry deletion failed; verify its outcome before retrying: #{e.message}"
    end

    def put_manifest(repo, tag, bytes, type)
      response = @connection.put("/v2/#{repo}/manifests/#{tag}") do |request|
        request.headers['Content-Type'] = type
        request.body = bytes
      end
      raise UnsafeOperation, "Registry rejected tag creation (HTTP #{response.status})" unless response.success?
      response
    rescue Faraday::Error => e
      raise UnsafeOperation, "Registry tag creation failed; verify its outcome before retrying: #{e.message}"
    end
  end
end

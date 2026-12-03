require 'cgi'

module RegistryExplorer
  module AccessHistoryHelpers
    ACCESS_LABELS = {unavailable: 'Unavailable', unverified: 'Not verified', available: 'No observed access'}.freeze
    ACCESS_REASONS = {
      'not_configured' => 'The registry API and filesystem do not expose access history. Notification collection is not configured.',
      'delivery_not_verified' => 'Collection is configured, but compatible notification delivery has not been verified. Registry capability and connectivity are unknown.',
      'access_not_verified' => 'Notifications were received, but a compatible access format has not been verified by an access event. Registry access capability or delivery may be unavailable.',
      'storage_unavailable' => 'Access history storage is unavailable. This is not evidence that images have not been accessed.',
      'notifications_verified' => 'Notification delivery has been verified. Missing observations do not mean an image has never been used.'
    }.freeze

    def registry_access
      RequestContext.current.access_history
    end

    def access_status_html
      history = registry_access
      label = {unavailable: 'Unavailable', unverified: 'Delivery not verified', available: 'Notifications verified'}.fetch(history.status.to_sym)
      detail = ACCESS_REASONS.fetch(history.reason, history.reason)
      detail += " Verified since #{history.verified_at}." if history.verified_at
      detail += " Last notification: #{history.last_notification_at}." if history.last_notification_at
      %(<details class="registry-access-status" data-access-status="#{history.status}"><summary>Access history: <strong>#{label}</strong></summary><p>#{CGI.escapeHTML(detail)}</p></details>)
    end

    def access_status_data
      history = registry_access
      {status: history.status, reason: history.reason, message: ACCESS_REASONS.fetch(history.reason, history.reason),
       verified_at: history.verified_at, last_notification_at: history.last_notification_at}
    end

    def access_html(record)
      @access_markup ||= {}
      return @access_markup[record] if @access_markup.key?(record)
      if record
        time = Time.at(Rational(record[:at], 1_000_000)).utc
        reference = record[:tag] ? "#{record[:repository]}:#{record[:tag]}" : "#{record[:repository]}@sha256:#{record[:digest]}"
        detail = "#{record[:kind].capitalize} #{record[:method]}: #{reference}, sha256:#{record[:digest]}. Client address reported by the registry; not proof of a completed image download or running container."
        html = %(<span class="registry-access-info" data-access-state="observed" title="#{CGI.escapeHTML(detail)}"><time datetime="#{time.iso8601(6)}">#{time.strftime('%Y-%m-%d %H:%M:%S')} UTC</time><small>#{CGI.escapeHTML(record[:ip] || 'IP unavailable')} &middot; #{CGI.escapeHTML(record[:method])}</small></span>)
      else
        history = registry_access
        label = ACCESS_LABELS.fetch(history.status.to_sym)
        detail = ACCESS_REASONS.fetch(history.reason, history.reason)
        detail += " Verified since #{history.verified_at}." if history.verified_at
        html = %(<span class="registry-access-empty" data-access-state="#{history.status}" title="#{CGI.escapeHTML(detail)}">#{label}</span>)
      end
      @access_markup[record] = html
    end
  end
end

module RegistryExplorer
  class RequestContext
    attr_accessor :snapshot, :session
    attr_reader :runtime

    def initialize(app = nil, runtime: nil)
      @app, @runtime = app, runtime
    end

    def self.current
      context = Fiber[:registry_explorer_context]
      context[1] if context && context[0].equal?(Thread.current)
    end

    def call(env)
      return @app.call(env) if self.class.current && !@runtime
      previous = Fiber[:registry_explorer_context]
      context = self.class.new(runtime: @runtime || Runtime.default)
      Fiber[:registry_explorer_context] = [Thread.current, context]
      @app.call(env)
    ensure
      Fiber[:registry_explorer_context] = previous if context
    end

    def attestations? = session.nil? || session[:attestations_exploring] == true
    def fresh = @snapshot = runtime.refresh
    def current_snapshot = @snapshot ||= runtime.browse
    def access_history = @access_history ||= runtime.access_history.snapshot
  end
end

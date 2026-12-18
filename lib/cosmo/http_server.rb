# frozen_string_literal: true

begin
  require "rack"
  require "webrick"
rescue LoadError => e
  raise LoadError, "Cosmo::HTTPServer requires `rack` and `webrick` gems, add them to your Gemfile (#{e.message})"
end

require "json"
require "cosmo/http_server/handler"
require "cosmo/http_server/health"
require "cosmo/http_server/ping"

module Cosmo
  # WEBrick server running the Rack app in a background thread.
  class HTTPServer
    # The host the server listens on unless configured.
    DEFAULT_HOST = "0.0.0.0"
    # The response for any other path.
    NOT_FOUND = [404, { "content-type" => "application/json" }, ['{"error":"not found"}']].freeze

    # Routing is done by middlewares, anything unmatched falls through to 404.
    #
    # @return [#call] the Rack app
    def self.app
      Rack::Builder.app do
        use Health
        use Ping
        run ->(_env) { NOT_FOUND }
      end
    end

    def initialize(app = self.class.app, port:, host: DEFAULT_HOST)
      @app = app
      @host = host
      @port = port
    end

    # Starts serving in a background thread.
    #
    # @return [self]
    def start
      @server = ::WEBrick::HTTPServer.new(
        BindAddress: @host,
        Port: @port,
        Logger: ::WEBrick::Log.new(IO::NULL),
        AccessLog: []
      )
      @server.mount("/", Handler, @app)
      @thread = Thread.new { @server.start }
      Logger.info "HTTP server listening on #{@host}:#{port}"
      self
    end

    # Shuts the server down and waits for its thread to finish. Does nothing when it isn't running.
    #
    # @return [void]
    def stop
      return unless @server

      @server.shutdown
      @thread&.join
      @server = @thread = nil
    end

    # Actual bound port, useful when started with port 0.
    #
    # @return [Integer]
    def port
      @server ? @server.listeners.first.addr[1] : @port
    end
  end
end

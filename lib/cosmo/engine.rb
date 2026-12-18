# frozen_string_literal: true

require "concurrent-ruby"

module Cosmo
  # Runs a worker process: starts the job and stream processors, and handles the signals that quiet or stop it.
  class Engine
    # The processor for each command: +jobs+ or +streams+.
    PROCESSORS = {
      jobs: Job::Processor,
      streams: Stream::Processor
    }.freeze

    INTERRUPT_TIMEOUT = 5 # Seconds each interrupted thread gets to run its ensure blocks after a timed out shutdown

    # Runs the {.instance}, see {#run}.
    #
    # @return [void]
    def self.run(...)
      instance.run(...)
    end

    # Processor classes a +type+ starts: the matching one, or all of them when it names none.
    #
    # @param type [String, Symbol, nil]
    # @return [Array<Class>]
    def self.processors_for(type)
      type && PROCESSORS.key?(type.to_sym) ? [PROCESSORS[type.to_sym]] : PROCESSORS.values
    end

    # The one engine of this process, which {.run} starts and {.stopping?} asks.
    #
    # @return [Engine]
    def self.instance
      @instance ||= new
    end

    # Whether this process's engine is shutting down or quiet, see {#stopping?}. False in a process that never built
    # one, such as a web server or a console.
    #
    # @return [Boolean]
    def self.stopping?
      @instance&.stopping? || false
    end

    attr_reader :concurrency

    def initialize
      @concurrency = Config.fetch(:concurrency, 1)
      @pool = Utils::ThreadPool.new(@concurrency)
      @running = Concurrent::AtomicBoolean.new
      @quiet = Concurrent::AtomicBoolean.new
      @http_server = nil
      @heartbeat = nil
    end

    # Starts the processors for +type+, blocks until a shutdown signal arrives, then shuts down.
    #
    # @param type [String, nil] +jobs+, +streams+, or nil for both
    # @param options [Hash] the parsed command options
    # @return [void]
    def run(type, options)
      handler = Utils::Signal.trap(:INT, :TERM, :TSTP, :CONT, :USR1, :TTIN)
      Logger.info "Starting processing, hit Ctrl-C to stop [concurrency=#{@concurrency}]"

      @processors = self.class.processors_for(type).map { _1.run(@pool, @running, options, quiet: @quiet) }
      if @running.false?
        Logger.warn "Shutting down... (No processors are running)"
        return
      end

      @heartbeat = Heartbeat.new(self, options:).start
      start_http_server

      signal = handle_shutdown(handler)
      Logger.info "Shutting down... (#{signal} received)"
      shutdown
    end

    # Tells whether the engine is still processing. It turns false once a shutdown starts, or when no processor
    # could start.
    #
    # @return [Boolean]
    def running?
      @running.true?
    end

    # Whether running jobs should stop early: the engine is shutting down, or quiet and fetching nothing new. Long jobs
    # check it to hand their work back, so a deploy doesn't wait for them. False until the engine runs.
    #
    # @return [Boolean]
    def stopping?
      return false unless @processors

      !running? || @quiet.true?
    end

    # The process state the heartbeat reports to the web UI.
    #
    # @return [String] +running+, +quiet+ (no new work fetched) or +stopping+
    def state
      return "stopping" unless running?

      @quiet.true? ? "quiet" : "running"
    end

    # Counts the threads working on a message now, for the heartbeat.
    #
    # @return [Integer] threads processing messages right now, across all processors
    def busy
      Array(@processors).sum(&:busy)
    end

    # Lists the jobs this process is running now, which the heartbeat writes so the web UI can show them.
    #
    # @return [Array<Hash>] the jobs running right now, across all processors, see {Job::Processor#jobs}
    def jobs
      Array(@processors).flat_map(&:jobs)
    end

    # Lists the streams and consumers each processor pulls from, for the heartbeat to show in the web UI.
    #
    # @return [Hash{Symbol => Array<String>}] what each running processor pulls from, keyed by processor type
    def subscriptions
      Array(@processors).to_h { [PROCESSORS.key(_1.class), _1.subscriptions] }
    end

    # Stops fetching, waits up to +Config[:timeout]+ seconds for in-flight work, hands whatever is still
    # running back to NATS and interrupts it, and unregisters the process.
    #
    # @return [void]
    def shutdown
      @running.make_false
      @heartbeat&.beat
      @http_server&.stop
      @pool.shutdown
      Logger.info "Pausing to allow jobs to finish..."
      terminate unless @pool.wait_for_termination(Config[:timeout])
      @heartbeat&.stop
      Logger.info "Bye!"
    end

    private

    # HTTPServer is autoloaded, so it's referenced only after the port is checked
    # to keep its optional dependencies (rack, webrick) unloaded otherwise.
    def start_http_server
      port = Config.dig(:http, :port)
      return unless port

      host = Config.dig(:http, :host) || HTTPServer::DEFAULT_HOST
      @http_server = HTTPServer.new(port: port, host: host).start
    end

    def handle_shutdown(handler)
      loop do
        signal = handler.wait
        case signal.to_s
        when "TSTP" then quiet
        when "CONT" then unquiet
        when "USR1" then drain_and_exit(handler)
        when "TTIN" then dump_threads
        else return signal
        end
      end
    end

    def quiet
      return unless @quiet.make_true

      Logger.info "Received TSTP, no new jobs will be fetched; finishing in-flight work"
      @heartbeat&.beat
    end

    def unquiet
      return unless @quiet.make_false

      Logger.info "Received CONT, resuming normal fetching"
      @heartbeat&.beat
    end

    def drain_and_exit(handler)
      return unless @quiet.make_true

      Logger.info "Received USR1, no new jobs will be fetched, exiting when work drains"
      @heartbeat&.beat
      Thread.new do
        @pool.wait_idle
        handler.push(:TERM)
      end
    end

    def terminate
      released = Array(@processors).sum(&:release)
      Logger.warn "Shutdown timed out after #{Config[:timeout]}s, released #{released} unfinished message(s) for redelivery"
      Array(@processors).each { _1.interrupt(INTERRUPT_TIMEOUT) }
    end

    def dump_threads
      threads = Thread.list
      Logger.warn "Received TTIN, dumping backtraces of #{threads.size} threads"
      threads.each do |thread|
        backtrace = thread.backtrace || ["<no backtrace available>"]
        tid = (thread.object_id ^ ::Process.pid).to_s(36)
        Logger.warn "Thread tid=#{tid} name=#{thread.name} [#{thread.status}]\n#{backtrace.join("\n")}"
      end
    end
  end
end

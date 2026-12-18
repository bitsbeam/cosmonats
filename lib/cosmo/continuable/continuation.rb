# frozen_string_literal: true

module Cosmo
  module Continuable
    # A {Continuable} job's progress: the steps it finished, the one it stopped in, how often it failed or resumed,
    # its {#ctx}, and what it waits for.
    class Continuation
      # The most bytes {#ctx} may take as JSON, since the job's message carries it.
      CTX_LIMIT = 64 * 1024

      # @return [Integer] failed runs before the message this run came from
      attr_reader :failures

      # @return [Integer] how many times the job resumed
      attr_reader :resumptions

      # @return [Hash] values kept between steps
      attr_reader :ctx

      # @return [Hash, nil] what the job waits for, once a step made it wait: +token+, +step+ (the step that waits, or
      #   the one whose fan-out it waits for), and +until+ (a Unix time), +signal+ or +batch+
      attr_reader :wait

      # @return [Array<String>] the signals whose steps this run finished: delete them once the job's message is settled
      attr_reader :consumed

      # Rebuilds a job's progress from the state its message carries, or starts fresh when there is none.
      #
      # @param state [Hash, nil] what the job's message carries, see {#state}
      # @param stopping [#call] whether the worker is stopping
      # @param jid [String, nil] the job's id
      # @param waits [API::Waits, nil] where signals are read; nil when the job runs inline, which can't wait
      def initialize(state = nil, stopping: -> { false }, jid: nil, waits: nil)
        state = Hash(state)
        @completed = Array(state[:completed]).map(&:to_s)
        @current = state[:current]&.then { |name, cursor| Step.new(name.to_s, cursor, resumed: true, continuation: self) }
        @failures = state[:failures].to_i
        @resumptions = state[:resumptions].to_i
        @ctx = Hash(state[:ctx])
        @signals = Hash(state[:signals]).transform_keys(&:to_s)
        @timeout = state[:timeout]
        @waits = state[:waits].to_i
        @stopping = stopping
        @jid = jid
        @store = waits
        @encountered = []
        @running = false
        @advanced = false
        @interrupted = false
        @wait = nil
        @batch = nil
        @consumed = []
      end

      # Runs a step, see {Continuable#step}.
      #
      # @param name [Symbol, String]
      # @param start [Object]
      # @param time [Integer, nil] a Unix time the step waits for before it runs
      # @yieldparam step [Step]
      # @return [void]
      # @raise [InvalidStepError]
      # @raise [NotImplementedError] when the job runs inline and the step waits
      def step(name, start:, time: nil)
        name = name.to_s
        validate!(name)
        @encountered << name
        return if @completed.include?(name)

        checkpoint! if @advanced
        wait_before(name, start, time) if time && @current&.name != name
        run(name, start) { yield _1 }
        wait_for_batch
      end

      # Waits for a signal, see {Continuable#await}.
      #
      # @param name [Symbol, String]
      # @param timeout [Integer, nil] seconds; nil waits at most +config.waits.max_wait+
      # @return [Hash, Symbol] the signal's data, or +:timeout+
      # @raise [InvalidStepError] outside a step
      # @raise [NotImplementedError] when the job runs inline
      def await(name, timeout: nil)
        name = name.to_s
        raise InvalidStepError, "await #{name} must be called inside a step" unless @running
        return @signals[name] if @signals.key?(name)

        data = waits!.signal_data(@jid, name)
        return @signals[name] = data if data
        return :timeout if @timeout == name

        timeout ||= Config.waits.max_wait&.then { Utils::Duration.parse(_1) }
        park!(step: @current.name, signal: name, until: timeout && (Time.now.to_i + timeout.to_i))
      end

      # Ends the job: no more steps run.
      #
      # @return [void]
      def halt!
        consume_signals
        throw self
      end

      # Makes the running step wait for +bid+ once it finishes, see {Continuable#fan_out}.
      #
      # @param bid [String]
      # @return [void]
      # @raise [InvalidStepError] when the step already fanned out
      def fanned_out(bid)
        raise InvalidStepError, "step #{@current.name} fans out twice" if @batch

        @batch = bid
      end

      # Tells whether the job is inside a step right now.
      #
      # @return [Boolean] whether a step is running
      def running?
        @running
      end

      # Names the step the job is inside right now.
      #
      # @return [String, nil] the name of the running step
      def step_name
        @current&.name if @running
      end

      # Stops the job if its worker is stopping: unwinds to the end of its +perform+.
      #
      # @return [void]
      def checkpoint!
        return unless @stopping.call

        @interrupted = true
        throw self
      end

      # Tells whether this run made progress, so a failure resumes the job instead of retrying it from the start.
      #
      # @return [Boolean] whether this run finished a step or moved a cursor
      def advanced?
        @advanced
      end

      # Tells whether the job stopped at a checkpoint because the worker is shutting down.
      #
      # @return [Boolean] whether a checkpoint stopped this run
      def interrupted?
        @interrupted
      end

      # Tells whether a step stopped the job to wait for a time, a signal or a batch.
      #
      # @return [Boolean] whether a step made the job wait
      def waiting?
        !@wait.nil?
      end

      # Builds what the job's message carries when it's published again, so the next run picks up where this one stopped.
      #
      # @param failures [Integer] failed runs so far
      # @param resumptions [Integer] resumptions so far
      # @return [Hash{Symbol => Object}] what the job's message carries: the steps it finished, the step it stopped in
      #   with its cursor, the counts, its ctx, the signals its step received, and how many times it waited
      # @raise [ArgumentError] when {#ctx} is larger than {CTX_LIMIT}
      def state(failures: @failures, resumptions: @resumptions)
        check_ctx!
        { completed: @completed, current: @current&.to_a, failures:, resumptions:, ctx: (@ctx unless @ctx.empty?),
          signals: (@signals unless @signals.empty?), timeout: @timeout, waits: (@waits if @waits.positive?) }.compact
      end

      private

      def validate!(name)
        raise InvalidStepError, "step #{name} is nested in step #{@current.name}" if @running
        raise InvalidStepError, "step #{name} appears twice" if @encountered.include?(name)
        return if @current.nil? || @current.name == name || @completed.include?(name)

        raise InvalidStepError, "step #{name} found, expected to resume from step #{@current.name}"
      end

      def run(name, start)
        @current ||= Step.new(name, start, resumed: false, continuation: self)
        @running = true
        @batch = nil
        yield @current
        @completed << name
        @current = nil
        @advanced = true
        consume_signals
      ensure
        @running = false
        @advanced ||= @current&.advanced? || false
      end

      def wait_before(name, start, time)
        @current = Step.new(name, start, resumed: false, continuation: self)
        park!(step: name, until: time)
      end

      def wait_for_batch
        bid = @batch or return

        @batch = nil
        park!(step: @completed.last, batch: bid)
      end

      def park!(**wait)
        waits!
        @waits += 1
        @wait = wait.compact.merge(token: @waits)
        throw self
      end

      def consume_signals
        @consumed.concat(@signals.keys)
        @signals = {}
        @timeout = nil
      end

      def waits!
        @store or raise NotImplementedError, "can't wait inline: waiting needs workers"
      end

      def check_ctx!
        return if @ctx.empty?

        size = Utils::Json.dump(@ctx).to_s.bytesize
        raise ArgumentError, "ctx takes #{size} bytes as JSON, more than #{CTX_LIMIT}" if size > CTX_LIMIT
      end
    end
  end
end

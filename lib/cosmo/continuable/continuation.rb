# frozen_string_literal: true

module Cosmo
  module Continuable
    # A {Continuable} job's progress: the steps it finished, the one it stopped in, and how often it failed or resumed.
    class Continuation
      # @return [Integer] failed runs before the message this run came from
      attr_reader :failures

      # @return [Integer] how many times the job resumed
      attr_reader :resumptions

      # @param state [Hash, nil] what the job's message carries, see {#state}
      # @param stopping [#call] whether the worker is stopping
      def initialize(state = nil, stopping: -> { false })
        state = Hash(state)
        @completed = Array(state[:completed]).map(&:to_s)
        @current = state[:current]&.then { |name, cursor| Step.new(name.to_s, cursor, resumed: true, continuation: self) }
        @failures = state[:failures].to_i
        @resumptions = state[:resumptions].to_i
        @stopping = stopping
        @encountered = []
        @running = false
        @advanced = false
        @interrupted = false
      end

      # Runs a step, see {Continuable#step}.
      #
      # @param name [Symbol, String]
      # @param start [Object]
      # @yieldparam step [Step]
      # @return [void]
      # @raise [InvalidStepError]
      def step(name, start:)
        name = name.to_s
        validate!(name)
        @encountered << name
        return if @completed.include?(name)

        checkpoint! if @advanced
        run(name, start) { yield _1 }
      end

      # Stops the job if its worker is stopping: unwinds to the end of its +perform+.
      #
      # @return [void]
      def checkpoint!
        return unless @stopping.call

        @interrupted = true
        throw self
      end

      # @return [Boolean] whether this run finished a step or moved a cursor
      def advanced?
        @advanced
      end

      # @return [Boolean] whether a checkpoint stopped this run
      def interrupted?
        @interrupted
      end

      # @param failures [Integer] failed runs so far
      # @param resumptions [Integer] resumptions so far
      # @return [Hash{Symbol => Object}] what the job's message carries: the steps it finished, the step it stopped in
      #   with its cursor, and the counts
      def state(failures: @failures, resumptions: @resumptions)
        { completed: @completed, current: @current&.to_a, failures:, resumptions: }.compact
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
        yield @current
        @completed << name
        @current = nil
        @advanced = true
      ensure
        @running = false
        @advanced ||= @current&.advanced? || false
      end
    end
  end
end

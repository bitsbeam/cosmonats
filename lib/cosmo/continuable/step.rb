# frozen_string_literal: true

module Cosmo
  module Continuable
    # A step of a {Continuable} job, and how far it got.
    class Step
      # @return [String]
      attr_reader :name

      # @return [Object] where the step got to: its +start:+, or what was last given to {#set!}
      attr_reader :cursor

      # Starts a step at +cursor+: its +start:+, or where an earlier run of the job stopped in it.
      #
      # @param name [String]
      # @param cursor [Object]
      # @param resumed [Boolean] whether an earlier run of the job stopped in this step
      # @param continuation [Continuation]
      def initialize(name, cursor, resumed:, continuation:)
        @name = name
        @cursor = cursor
        @initial_cursor = cursor
        @resumed = resumed
        @continuation = continuation
      end

      # Saves where the step got to, then stops the job here if its worker is stopping. The cursor must be a JSON
      # value, as the job's message carries it: a Symbol comes back as a String, a Time as a String.
      #
      # @param cursor [Object]
      # @return [void]
      def set!(cursor)
        @cursor = cursor
        checkpoint!
      end

      # Moves the cursor one past +from+, or past itself, see {#set!}.
      #
      # @param from [#succ, nil]
      # @return [void]
      # @raise [ArgumentError] when the cursor can't be moved on
      def advance!(from: nil)
        from = cursor if from.nil?
        raise ArgumentError, "cursor #{from.inspect} of step #{name} has no succ" unless from.respond_to?(:succ)

        set!(from.succ)
      end

      # Stops the job here if its worker is stopping.
      #
      # @return [void]
      def checkpoint!
        @continuation.checkpoint!
      end

      # Tells whether the job is coming back to this step, so it can skip what it already did.
      #
      # @return [Boolean] whether an earlier run of the job stopped in this step
      def resumed?
        @resumed
      end

      # Tells whether this run made progress in the step.
      #
      # @return [Boolean] whether this run moved the cursor
      def advanced?
        @cursor != @initial_cursor
      end

      # The step as the job's message carries it.
      #
      # @return [Array(String, Object)] the name and the cursor
      def to_a
        [name, cursor]
      end
    end
  end
end

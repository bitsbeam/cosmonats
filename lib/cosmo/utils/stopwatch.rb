# frozen_string_literal: true

module Cosmo
  module Utils
    # Measures how long something took.
    class Stopwatch
      def initialize
        reset
      end

      # Milliseconds since the stopwatch was created or last reset.
      #
      # @return [Float] A number of elapsed milliseconds
      def elapsed_millis
        (clock_time - @started_at).round(2)
      end

      # Seconds since the stopwatch was created or last reset.
      #
      # @return [Float] A number of elapsed seconds
      def elapsed_seconds
        (elapsed_millis / 1_000).round(2)
      end

      # Starts counting again from now.
      #
      # @return [void]
      def reset
        @started_at = clock_time
      end

      private

      # Reads the monotonic clock in milliseconds, so a change to the system time doesn't skew the result.
      #
      # @return [Float]
      def clock_time
        Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
      end
    end
  end
end

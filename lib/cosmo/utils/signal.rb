# frozen_string_literal: true

module Cosmo
  module Utils
    # Traps process signals and hands them to a thread that waits for them.
    class Signal
      # Traps the given signals, see {#initialize}.
      #
      # @return [Signal]
      def self.trap(...)
        new(...)
      end

      # Traps each of +signals+, queueing it for {#wait} when it arrives.
      #
      # @param signals [Array<Symbol, String>] signals to trap
      def initialize(*signals)
        @queue = Queue.new
        signals.each { |s| ::Signal.trap(s) { push(s) } }
      end

      # Blocks until a trapped signal arrives.
      #
      # @return [Symbol, String] the signal
      def wait
        @queue.pop # Wait indefinitely for a signal
      end

      # Queues +signal+ for {#wait}, as a trap does. The engine also calls it to stop itself once its work drains.
      #
      # @param signal [Symbol, String]
      # @return [void]
      def push(signal)
        @queue.push(signal)
      end
    end
  end
end

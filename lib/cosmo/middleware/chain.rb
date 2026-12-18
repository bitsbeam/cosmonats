# frozen_string_literal: true

module Cosmo
  # Code that runs around every job, and the middleware Cosmo ships with.
  module Middleware
    # An ordered list of middleware classes wrapped around job execution, outermost first.
    #
    # A middleware is any class whose instances respond to +call(job, data, message)+ and yield to run
    # the rest of the chain. Every invocation builds fresh instances, so a middleware may keep per-job
    # state in instance variables. Adding a class that is already in the chain moves it instead.
    #
    #   class Timing
    #     def initialize(threshold:) = @threshold = threshold
    #
    #     def call(job, data, message)
    #       yield
    #     end
    #   end
    #
    #   Cosmo.configure do |config|
    #     config.server_middleware { |c| c.add Timing, threshold: 5 }
    #   end
    class Chain
      include Enumerable

      # A middleware class and the arguments it's built with.
      Entry = Struct.new(:klass, :args, :kwargs) do
        # Builds the middleware with its stored arguments. The chain calls it on every invocation.
        #
        # @return [Object] a new instance of the middleware class
        def build
          klass.new(*args, **kwargs)
        end
      end

      # Creates an empty chain, yielding it to the block for setup when one is given.
      #
      # @yieldparam chain [Chain]
      def initialize
        @entries = []
        yield self if block_given?
      end

      # Yields each entry, outermost first.
      #
      # @yieldparam entry [Entry]
      # @return [Array<Entry>]
      def each(&)
        @entries.each(&)
      end

      # Appends +klass+, so it runs innermost, closest to the job.
      #
      # @param klass [Class]
      # @param args [Array] passed to the middleware's +new+
      # @param kwargs [Hash] passed to the middleware's +new+
      # @return [Chain]
      def add(klass, *args, **kwargs)
        remove(klass)
        @entries << Entry.new(klass, args, kwargs)
        self
      end

      # Inserts +klass+ first, so it runs outermost.
      #
      # @param klass [Class]
      # @param args [Array] passed to the middleware's +new+
      # @param kwargs [Hash] passed to the middleware's +new+
      # @return [Chain]
      def prepend(klass, *args, **kwargs)
        remove(klass)
        @entries.unshift(Entry.new(klass, args, kwargs))
        self
      end

      # Inserts +klass+ right before +existing+, or first when +existing+ is not in the chain.
      #
      # @param existing [Class]
      # @param klass [Class]
      # @param args [Array] passed to the middleware's +new+
      # @param kwargs [Hash] passed to the middleware's +new+
      # @return [Chain]
      def insert_before(existing, klass, *args, **kwargs)
        entry = take(klass, args, kwargs)
        @entries.insert(index(existing) || 0, entry)
        self
      end

      # Inserts +klass+ right after +existing+, or last when +existing+ is not in the chain.
      #
      # @param existing [Class]
      # @param klass [Class]
      # @param args [Array] passed to the middleware's +new+
      # @param kwargs [Hash] passed to the middleware's +new+
      # @return [Chain]
      def insert_after(existing, klass, *args, **kwargs)
        entry = take(klass, args, kwargs)
        position = index(existing)
        @entries.insert(position ? position + 1 : @entries.size, entry)
        self
      end

      # Drops +klass+ from the chain, when it is there.
      #
      # @param klass [Class]
      # @return [Chain]
      def remove(klass)
        @entries.delete_if { _1.klass == klass }
        self
      end

      # Tells whether +klass+ is in the chain.
      #
      # @param klass [Class]
      # @return [Boolean]
      def exists?(klass)
        @entries.any? { _1.klass == klass }
      end
      alias include? exists?

      # Tells whether the chain has no middleware, in which case {#invoke} just runs the block.
      #
      # @return [Boolean]
      def empty?
        @entries.empty?
      end

      # Removes every middleware, so {#invoke} just runs the block.
      #
      # @return [Chain]
      def clear
        @entries.clear
        self
      end

      # Runs the block wrapped in every middleware, passing +args+ to each one's +call+.
      #
      # @param args [Array] passed to every middleware's +call+
      # @yieldreturn [Object]
      # @return [Object] the outermost middleware's return value, normally the block's
      def invoke(*args, &)
        return yield if empty?

        traverse(map(&:build), 0, args, &)
      end

      private

      def traverse(chain, position, args, &block)
        return yield if position >= chain.size

        chain[position].call(*args) { traverse(chain, position + 1, args, &block) }
      end

      def index(klass)
        @entries.index { _1.klass == klass }
      end

      def take(klass, args, kwargs)
        position = index(klass)
        position ? @entries.delete_at(position) : Entry.new(klass, args, kwargs)
      end
    end
  end
end

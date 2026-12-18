# frozen_string_literal: true

require "logger"
require "forwardable"

module Cosmo
  # Cosmo's logger, with a per-thread context such as the running job's jid.
  module Logger
    TRACE = -1 # Below DEBUG; opt in with COSMO_LOG_LEVEL=trace for high-frequency polling/loop noise

    # Tags added to every log line of the current thread.
    module Context
      # The thread variable holding the context.
      KEY = :cosmo_context

      # Merges +options+ into the current thread's log context, restoring the previous one after the block when given.
      #
      # @param options [Hash]
      # @yieldreturn [Object]
      # @return [Object, nil] the block's result
      def self.with(**options)
        prev = current
        Thread.current[KEY] = prev.merge(options)
        yield if block_given?
      ensure
        Thread.current[KEY] = prev if block_given?
      end

      # Removes +keys+ from the current thread's log context.
      #
      # @param keys [Array<Symbol>]
      # @return [nil]
      def self.without(*keys)
        Thread.current[KEY] = current.except(*keys)
        nil
      end

      # The current thread's log context, created empty on first use.
      #
      # @return [Hash] the current thread's log context
      def self.current
        Thread.current[KEY] ||= {}
        Thread.current[KEY]
      end
    end

    # Turns a log entry into one line with its time, level and context.
    class BaseFormatter < ::Logger::Formatter
      # A short id for the current thread, printed on every log line so a thread's lines can be told apart.
      #
      # @return [String] the current thread's id, in base 36
      def tid
        (Thread.current.object_id ^ pid).to_s(36)
      end

      # The process id printed on every log line.
      #
      # @return [Integer]
      def pid
        ::Process.pid
      end
    end

    # The default log format: time, level, context tags and the message.
    class SimpleFormatter < BaseFormatter
      # Formats one log line: UTC time, level, pid, thread id, the context tags and the message.
      #
      # @param severity [String]
      # @param time [Time]
      # @param _ [String, nil] the progname, unused
      # @param msg [String, Exception, Object]
      # @return [String] the line, with the current {Context}
      def call(severity, time, _, msg)
        options = Context.current.compact.map { |k, v| "#{k}=#{v}" }.join(" ")
        options &&= " #{options}" unless options.empty?
        "#{time.utc.iso8601(3)} #{severity} pid=#{pid} tid=#{tid}#{options}: #{msg2str(msg)}\n"
      end
    end

    # Adds TRACE (below DEBUG) on top of stdlib's fixed DEBUG..UNKNOWN severities.
    class Instance < ::Logger
      # Logs at TRACE.
      #
      # @param progname [String, nil]
      # @yieldreturn [String] the message, built only when TRACE is enabled
      # @return [true]
      def trace(progname = nil, &)
        add(TRACE, nil, progname, &)
      end

      # Names TRACE entries +TRACE+, leaving the stdlib names for the other levels.
      #
      # @param severity [Integer]
      # @return [String]
      def format_severity(severity)
        severity == TRACE ? "TRACE" : super
      end
    end

    class << self
      extend Forwardable

      delegate %i[info error debug warn fatal] => :instance
    end

    # Dropped when the logger has no TRACE level (a plain +::Logger+), rather than flooding its DEBUG.
    #
    # @return [void]
    def self.trace(...)
      instance.trace(...) if instance.respond_to?(:trace)
    end

    # Same as {Context.with}.
    #
    # @return [Object, nil]
    def self.with(...)
      Context.with(...)
    end

    # Same as {Context.without}.
    #
    # @return [nil]
    def self.without(...)
      Context.without(...)
    end

    # The shared logger, built on first use with {SimpleFormatter} and the +COSMO_LOG_LEVEL+ level, info by default.
    #
    # @return [::Logger] the logger Cosmo writes to, stdout by default
    def self.instance
      @instance ||= Instance.new($stdout).tap do |logger|
        logger.formatter = SimpleFormatter.new
        logger.level = coerce_level(ENV.fetch("COSMO_LOG_LEVEL", "info"))
      end
    end

    # Turns a level name or number into a severity, accepting +trace+, which stdlib's coerce doesn't know.
    #
    # @param level [Symbol, String, Integer]
    # @return [Integer] the severity, {TRACE} included
    def self.coerce_level(level)
      level.to_s.downcase == "trace" ? TRACE : ::Logger::Severity.coerce(level)
    end

    # Replaces the logger Cosmo writes to.
    #
    # @param logger [::Logger] any stdlib-compatible logger. Its formatter is left alone, so context such as
    #   +jid+ and +elapsed+ is only printed when it uses {SimpleFormatter}.
    # @return [void]
    def self.instance=(logger)
      @instance = logger
    end

    # +COSMO_LOG_LEVEL+, when set, wins over +level+.
    #
    # @param level [Symbol, String, Integer] +:trace+, +:debug+, +:info+, +:warn+, +:error+, or +:fatal+
    # @return [void]
    def self.level=(level)
      instance.level = coerce_level(ENV.fetch("COSMO_LOG_LEVEL", level))
    end
  end
end

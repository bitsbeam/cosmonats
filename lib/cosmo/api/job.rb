# frozen_string_literal: true

require "time"

module Cosmo
  module API
    # A job stored in a stream, as the web UI shows it: its payload, headers and where it goes next.
    class Job
      attr_reader :message, :stream

      # Wraps a message read from +stream+ for display.
      #
      # @param stream [String] the stream the message was read from
      # @param message [NATS::JetStream::API::RawStreamMsg]
      def initialize(stream, message)
        @stream = stream
        @message = message
      end

      # The job's payload, parsed once from the message body; nil when the body isn't JSON.
      #
      # @return [Hash, nil] the parsed job payload
      def data
        @data ||= Utils::Json.parse(@message.data)
      end

      # The message's position in its stream, which the web UI uses to retry, run or delete the job.
      #
      # @return [Integer, String] the message's stream sequence, a String when read by direct get
      def seq
        @message.seq
      end

      # The message's NATS headers, which carry a scheduled or dead job's routing and its last failure.
      #
      # @return [Hash{String => String}, nil]
      def headers
        @message.headers
      end

      # When a delayed job is due, as Unix seconds; nil when it has no due time or the header is malformed.
      #
      # @return [Integer, nil] when a delayed job is due, from its +Nats-Schedule+ (+@at <time>+) or, for one
      #   enqueued before delayed jobs became NATS schedules, +X-Execute-At+
      def execute_at
        schedule = headers&.dig(NATS::JetStream::Header::SCHEDULE)
        return Time.iso8601(schedule.delete_prefix("@at ")).to_i if schedule&.start_with?("@at ")

        headers&.dig("X-Execute-At")&.to_i
      rescue ::ArgumentError
        nil
      end

      # The job stream a scheduled or dead job belongs to, since the stream it sits in is +scheduled+ or +dead+.
      #
      # @return [String, nil] the stream a scheduled or dead job belongs to, from +X-Stream+
      def x_stream
        headers&.dig("X-Stream")
      end

      # Where the job is published when the web UI retries it or enqueues it now.
      #
      # @return [String, nil] the subject a scheduled or dead job is dispatched to, from +X-Subject+
      def x_subject
        headers&.dig("X-Subject")
      end

      # The subject the message is stored under in its stream.
      #
      # @return [String]
      def subject
        @message.subject
      end

      # The class of the error the job last failed with, as the dead jobs page shows it.
      #
      # @return [String, nil] the last failure's exception class, from +X-Error-Class+
      def error_class
        headers&.dig("X-Error-Class")
      end

      # The message of the error the job last failed with, as the dead jobs page shows it.
      #
      # @return [String, nil] the last failure's message, from +X-Error-Message+
      def error_message
        headers&.dig("X-Error-Message")
      end

      # The backtrace of the job's last failure, its frames joined into one header value.
      #
      # @return [String, nil] the last failure's backtrace as one line, from +X-Error-Backtrace+
      def error_backtrace
        headers&.dig("X-Error-Backtrace")
      end

      # Splits the backtrace header back into frames, one per line on the dead jobs page.
      #
      # @return [Array<String>] the backtrace frames, which travel as a single header line
      def error_backtrace_lines
        error_backtrace.to_s.split(::Cosmo::Job::Failure::BACKTRACE_SEPARATOR)
      end

      # Tells whether the message records a failure, so the web UI shows its error.
      #
      # @return [Boolean] whether the message carries a failure
      def error?
        !error_class.to_s.empty? || !error_message.to_s.empty?
      end

      # The raw ISO 8601 time NATS stored the message at; {#stored_at} parses it.
      #
      # @return [String, nil] the +Nats-Time-Stamp+ header
      def timestamp
        headers&.dig(NATS::JetStream::Header::TIME_STAMP)
      end

      # When NATS stored the message, which for a dead job is when it was given up on.
      #
      # @return [Time, nil] when the message was stored in its stream, parsed from +Nats-Time-Stamp+
      def stored_at
        Time.iso8601(timestamp) if timestamp
      rescue ::ArgumentError
        nil
      end
    end
  end
end

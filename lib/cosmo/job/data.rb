# frozen_string_literal: true

require "json"
require "time"

module Cosmo
  module Job
    # A job's message: its payload, subject and headers, built from its class, arguments and options.
    class Data
      # A job's options unless its class or the config sets them.
      DEFAULTS = { stream: :default, retry: 3, dead: true, limit: nil }.freeze

      # A jid ends up in the +Nats-Msg-Id+ header and in the subject of a delayed job, so it is one NATS subject token.
      JID_FORMAT = /\A[\w-]{1,128}\z/

      # Subjects of delayed jobs, +cosmo.delayed.<underscored_class_name>.<jid>+: one NATS +@at+ schedule per job, kept
      # in the +scheduled+ stream apart from the +jobs.scheduled+ subjects the scheduler consumes and the +cosmo.cron+
      # ones the Crons tab lists. The class in the subject lets one wildcard purge every delayed job of a class.
      SUBJECT_PREFIX = "cosmo.delayed"

      # How many times a job is retried when neither the call nor its class sets +retry:+.
      #
      # @return [Integer] +max_retries+ from the config, or the built-in default
      def self.default_retry
        Config[:max_retries] || DEFAULTS[:retry]
      end

      attr_reader :jid

      # Builds the job's message from its class name, arguments and options, generating a jid unless +jid:+ is
      # given. An +at:+ or +in:+ option makes it a delayed job.
      #
      # @param class_name [String]
      # @param args [Array]
      # @param options [Hash, nil] job options, +stream:+ is required, +jid:+ replaces the generated job id, +msg_id:+
      #   the dedup id
      # @raise [ArgumentError] when no stream is given, or +jid:+ is not 1-128 letters, digits, +-+ or +_+
      def initialize(class_name, args, options = nil)
        @class_name = class_name
        @args = args
        @options = Hash(options)
        validate!

        @at = @options[:at].to_i if @options[:at]
        @at ||= Time.now.to_i + @options[:in].to_i if @options[:in]
        @subject = @options[:subject] if @options[:subject]

        @jid = @options[:jid]&.to_s || SecureRandom.hex(12)
      end

      # The batch the job counts toward, carried in its payload so the worker can report back when it finishes.
      #
      # @return [String, nil] the id of the batch the job belongs to
      def batch_id
        @options[:batch_id]
      end

      # The progress a resumed {Continuable} job carries in its payload, so it picks up where it stopped.
      #
      # @return [Hash, nil] a resumed {Continuable} job's progress, see {Continuable::Continuation#state}
      def continuation
        @options[:continuation]
      end

      # The stream the job is published to, which for a delayed job is +scheduled+ until it is due.
      #
      # @param target [Boolean] true returns the job's own stream even when it is delayed
      # @return [Symbol] the stream the job is published to: +scheduled+ for a delayed job unless +target+
      def stream(target: false)
        return @options[:stream] if target

        @at ? :scheduled : @options[:stream]
      end

      # Picks the subject the job is published to, including its lane on a stream with lanes.
      #
      # @return [String] the subject the job is published to: +cosmo.delayed.<class>.<jid>+ for a delayed job, else
      #   the custom +subject:+ option, or the one derived from its stream and class
      def subject
        return "#{SUBJECT_PREFIX}.#{Utils::String.underscore(@class_name)}.#{jid}" if @at

        @subject || subject_for(stream)
      end

      # Builds the message headers: the dedup id that makes a repeated enqueue a no-op within the stream's
      # +duplicate_window+, and for a delayed job its NATS schedule.
      #
      # @return [Hash{String => String}] dedup id (the +msg_id:+ option, else the jid), plus for a delayed job the NATS
      #   schedule that fires it at its time into the +scheduled+ stream, and where the scheduler dispatches it on from there
      def headers
        headers = { NATS::JetStream::Header::MSG_ID => @options[:msg_id] || jid }
        return headers unless @at

        target = stream(target: true)
        headers.merge(
          NATS::JetStream::Header::SCHEDULE => "@at #{Time.at(@at).utc.iso8601}",
          NATS::JetStream::Header::SCHEDULE_TARGET => subject_for(StreamFilter::SCHEDULED),
          "X-Stream" => target.to_s,
          "X-Subject" => @subject || subject_for(target)
        )
      end

      # Builds the payload a worker reads: jid, class, args, the retry and dead settings, and the batch and
      # continuation when set.
      #
      # @return [Hash{Symbol => Object}] the published payload
      def as_json
        json = { jid: jid, class: @class_name, args: @args, retry: retries, dead: dead }
        json[:batch_id] = batch_id if batch_id
        json[:continuation] = continuation if continuation
        json
      end

      # Dumps {#as_json} as JSON, so the data can be passed straight to +JSON.generate+.
      #
      # @param _args [Array] ignored, accepted for +JSON.generate+ compatibility
      # @return [String, nil]
      def to_json(*_args)
        Utils::Json.dump(as_json)
      end

      private

      def subject_for(stream)
        Lane.subject(stream, Utils::String.underscore(@class_name), lane_key)
      end

      # The +lane+ option, else the batch, so a batch's jobs share a lane, else the jid, spreading jobs over the lanes.
      def lane_key
        @options.fetch(:lane) { batch_id || jid }
      end

      def validate!
        raise ArgumentError, "stream is not provided" unless @options[:stream]
        raise ArgumentError, "jid must be 1-128 letters, digits, - or _" if @options[:jid] && !@options[:jid].to_s.match?(JID_FORMAT)
      end

      def retries
        return self.class.default_retry if @options[:retry].nil?
        return 0 if @options[:retry] == false

        @options[:retry]
      end

      def dead
        @options[:dead].nil? ? DEFAULTS[:dead] : @options[:dead]
      end
    end
  end
end

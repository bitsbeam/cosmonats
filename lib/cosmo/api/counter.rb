# frozen_string_literal: true

module Cosmo
  module API
    # Base for NATS counters (+Nats-Incr+) kept in a stream of their own. A subclass names it with +STREAM_NAME+ and
    # +DESCRIPTION+ and may extend {.stream_config}; every instance counts under its namespace in that stream.
    class Counter
      # Creates the counters stream, or brings an existing one up to {.stream_config}.
      #
      # @return [void]
      def self.setup!
        Client.instance.setup_stream(self::STREAM_NAME, stream_config)
      end

      # Every stored counter message carries the running total, so only the last one per subject is kept.
      #
      # @return [Hash]
      def self.stream_config
        { subjects: ["#{self::STREAM_NAME}.>"], allow_msg_counter: true, allow_direct: true, max_msgs_per_subject: 1,
          num_replicas: Config.services.num_replicas, description: self::DESCRIPTION }
      end

      # Sets up counters whose keys all sit under +namespace+ in the class's stream.
      #
      # @param namespace [String] the subject segment every key of this instance counts under
      def initialize(namespace)
        @namespace = namespace
      end

      # Adds +by+ to +key+, raising when the counter can't be written.
      #
      # @param key [Symbol, String]
      # @param by [Integer]
      # @param msg_id [String, nil] see {#publish}
      # @return [Integer, nil] see {#publish}
      def increment!(key, by: 1, msg_id: nil)
        publish(key, "+#{by}", msg_id: msg_id)
      end
      alias incr! increment!

      # Adds +by+ to +key+ like {#increment!}, but logs a counter that can't be written instead of raising.
      #
      # @param key [Symbol, String]
      # @param by [Integer]
      # @param msg_id [String, nil]
      # @return [Integer, nil] nil also when the counter can't be written
      def increment(key, by: 1, msg_id: nil)
        safely(key) { increment!(key, by:, msg_id:) }
      end
      alias incr increment

      # Subtracts +by+ from +key+, raising when the counter can't be written.
      #
      # @param key [Symbol, String]
      # @param by [Integer]
      # @param msg_id [String, nil] see {#publish}
      # @return [Integer, nil] see {#publish}
      def decrement!(key, by: 1, msg_id: nil)
        publish(key, "-#{by}", msg_id: msg_id)
      end
      alias decr! decrement!

      # Subtracts +by+ from +key+ like {#decrement!}, but logs a counter that can't be written instead of raising.
      #
      # @param key [Symbol, String]
      # @param by [Integer]
      # @param msg_id [String, nil]
      # @return [Integer, nil] nil also when the counter can't be written
      def decrement(key, by: 1, msg_id: nil)
        safely(key) { decrement!(key, by:, msg_id:) }
      end
      alias decr decrement

      # Drops +key+'s counter, so it reads 0 again.
      #
      # @param key [Symbol, String]
      # @return [Integer, nil] the number of messages purged
      def reset(key)
        client.purge(self.class::STREAM_NAME, subject(key))
      end
      alias purge reset

      # Reads +key+'s counter, answering 0 when NATS can't be reached, so a caller that only shows counts doesn't fail.
      #
      # @param key [Symbol, String]
      # @return [Integer] the counter's value, 0 when it was never written or can't be read
      def get(key)
        get!(key)
      rescue NATS::JetStream::Error::ServiceUnavailable, NATS::IO::Timeout
        0
      end

      # Reads +key+'s counter like {#get}, but raises when it can't be read instead of answering 0.
      #
      # @param key [Symbol, String]
      # @return [Integer] the counter's value, 0 when it was never written
      # @raise [NATS::JetStream::Error::ServiceUnavailable, NATS::IO::Timeout] when the counter can't be read
      def get!(key)
        raw = client.get_message(self.class::STREAM_NAME, direct: true, subject: subject(key))
        Utils::Json.parse(raw.data, default: { "val" => 0 })[:val].to_i
      rescue NATS::JetStream::Error::NotFound
        0
      end

      private

      def safely(key)
        yield
      rescue StandardError => e
        Logger.debug "#{self.class::STREAM_NAME} #{key} counter error: #{e.class} #{e.message}"
        nil
      end

      # Applies the +Nats-Incr+ delta +value+ (such as +"+1"+) to +key+, creating the counters stream once when
      # it is missing.
      #
      # @param msg_id [String, nil] when given, sent as Nats-Msg-Id so a redelivered
      #   caller (e.g. a job whose ack was lost and retried) collapses onto the
      #   stream's duplicate_window instead of double-applying the +/- delta.
      # @return [Integer, nil] the resulting counter value, or +nil+ when this exact
      #   +msg_id+ was already applied (a deduped publish's PubAck carries no +val+
      #   at all -- coercing that to 0 would look identical to "counter is now 0",
      #   so callers must treat +nil+ as "no new information" rather than a real value).
      def publish(key, value, msg_id: nil)
        rescued = nil
        headers = { "Nats-Incr" => value }
        headers[NATS::JetStream::Header::MSG_ID] = msg_id if msg_id

        begin
          ack = client.publish(subject(key), "", header: headers)
          ack.val.to_i unless ack.duplicate
        rescue NATS::JetStream::Error::NoStreamResponse
          raise if rescued

          rescued = true
          client.create_stream(self.class::STREAM_NAME, self.class.stream_config)
          retry
        end
      end

      def subject(key)
        "#{self.class::STREAM_NAME}.#{@namespace}.#{key}"
      end

      def client
        @client ||= Client.instance
      end
    end
  end
end

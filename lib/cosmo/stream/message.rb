# frozen_string_literal: true

require "forwardable"

module Cosmo
  module Stream
    # A message a stream class receives, with its payload already deserialized.
    class Message
      extend Forwardable

      delegate %i[subject reply header metadata ack nak term in_progress] => :@msg
      delegate %i[timestamp num_delivered num_pending] => :metadata
      alias nack nak

      # Wraps a raw NATS message, whose payload +serializer+ decodes when it is read.
      #
      # @param msg [NATS::Msg]
      # @param serializer [#deserialize, nil] defaults to {Serializer}
      def initialize(msg, serializer: nil)
        @msg = msg
        @serializer = serializer || Serializer
      end

      # The payload, decoded by the stream's serializer anew on every call.
      #
      # @return [Object] the deserialized payload
      def data
        @serializer.deserialize(@msg.data)
      end

      # The message's position in its stream, the same on every delivery.
      #
      # @return [Integer]
      def stream_sequence
        metadata.sequence.stream
      end

      # The message's position in this consumer's deliveries, which grows on every delivery, redeliveries included.
      #
      # @return [Integer]
      def consumer_sequence
        metadata.sequence.consumer
      end
    end
  end
end

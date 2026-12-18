# frozen_string_literal: true

require "json"

module Cosmo
  module Stream
    # The default stream serializer: JSON.
    module Serializer
      module_function

      # Turns +data+ into the JSON payload a stream message carries.
      #
      # @param data [Object]
      # @return [String, nil] JSON, or nil when +data+ cannot be dumped
      def serialize(data)
        Utils::Json.dump(data)
      end

      # Parses a message payload back into Ruby data, keeping its keys as strings.
      #
      # @param payload [String]
      # @return [Object, nil] the parsed JSON with string keys, or nil when it is malformed
      def deserialize(payload)
        Utils::Json.parse(payload, symbolize_names: false)
      end
    end
  end
end

# frozen_string_literal: true

require "json"

module Cosmo
  module Stream
    # A stream class's options: its stream, consumer, batch size and publisher.
    class Data
      # A stream class's options unless it sets them.
      DEFAULTS = {
        batch_size: 100,
        fetch_timeout: 10.0,
        consumer: {
          ack_policy: "explicit",
          max_deliver: 1,
          max_ack_pending: 3,
          ack_wait: 30,
          subjects: ["%{name}.>"]
        },
        publisher: { subject: "%{name}.default", serializer: nil }
      }.freeze
    end
  end
end

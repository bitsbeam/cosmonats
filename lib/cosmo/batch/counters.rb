# frozen_string_literal: true

require "cosmo/api/counter"

module Cosmo
  class Batch
    # Every batch's total, pending, and failed counters, in the +_cosmobatches+ stream. They are purged once the batch
    # finishes, and expire +config.batches.expiry+ after their last update otherwise, along with the batch's KV state.
    class Counters < API::Counter
      # The stream of batch counters.
      STREAM_NAME = "_cosmobatches"
      # The stream's description in NATS.
      DESCRIPTION = "Cosmo batch progress"

      # The counters stream's config, with +max_age+ set to +config.batches.expiry+ so an abandoned batch's counters
      # expire.
      #
      # @return [Hash]
      def self.stream_config
        super.merge(max_age: Config.to_ns(Utils::Duration.parse(Config.batches.expiry)))
      end
    end
  end
end

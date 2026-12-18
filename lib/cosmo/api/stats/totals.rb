# frozen_string_literal: true

module Cosmo
  module API
    module Stats
      # Processed and failed job totals across all workers, in the +_cosmototals+ counters. They never expire.
      class Totals < Counter
        # The stream of processed and failed totals.
        STREAM_NAME = "_cosmototals"
        # The stream's description in NATS.
        DESCRIPTION = "Cosmo statistics"

        # The shared counters of the +jobs+ namespace, so every caller reads and bumps the same totals.
        #
        # @return [Totals]
        def self.instance
          @instance ||= new("jobs")
        end

        # Reads how many job runs succeeded, across every worker.
        #
        # @return [Integer]
        def processed
          get(:processed)
        end

        # Reads how many job attempts raised, across every worker, retries included.
        #
        # @return [Integer]
        def failed
          get(:failed)
        end
      end
    end
  end
end

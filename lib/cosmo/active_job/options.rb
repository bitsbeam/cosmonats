# frozen_string_literal: true

module Cosmo
  module ActiveJobAdapter
    # Adds +cosmo_options+ to ActiveJob classes.
    #
    #   class MyJob < ApplicationJob
    #     cosmo_options retry: 5, dead: false, retry_in: ->(count, exception) { count * 30 }
    #
    #     def perform(user_id)
    #       # ...
    #     end
    #   end
    #
    # Options mirror those accepted by +Cosmo::Job+:
    #   retry:    [Integer, Boolean]  Number of retries before giving up (default: 3). +false+ means 0 (no retries)
    #   dead:     [Boolean]  Move to DLQ when retries exhausted? (default: true)
    #   stream:   [Symbol]   Override the NATS stream (default: derived from queue_name)
    #   retry_in: [Proc]     <tt>->(count, exception) { }</tt> computing seconds to wait before redelivering a
    #             failed job (+count+ is the 1-based delivery attempt that just failed). Falls back to the
    #             default backoff if unset, non-numeric/non-positive, or raising.
    module Options
      # The options +cosmo_options+ accepts.
      VALID_OPTIONS = %i[retry dead stream retry_in].freeze

      # Gives the ActiveJob class +cosmo_options+.
      #
      # @param base [Class]
      # @return [void]
      def self.included(base)
        base.extend(ClassMethods)
      end

      # Adds +cosmo_options+ to ActiveJob classes.
      module ClassMethods
        # Set Cosmo-specific options for this job class.
        # Merges with any options inherited from a superclass.
        # Raises +ArgumentError+ for unknown keys.
        #
        # @param opts [Hash] see {Options}
        # @return [Hash] the class's options
        def cosmo_options(**opts)
          unknown = opts.keys - Cosmo::ActiveJobAdapter::Options::VALID_OPTIONS
          raise ::ArgumentError, "Unknown cosmo_options key(s): #{unknown.join(", ")}" if unknown.any?

          @cosmo_options = get_cosmo_options.merge(opts)
        end

        # Returns the resolved options, walking up the inheritance chain.
        # @return [Hash]
        def get_cosmo_options # rubocop:disable Naming/AccessorMethodName
          if @cosmo_options
            @cosmo_options.dup
          elsif superclass.respond_to?(:get_cosmo_options)
            superclass.get_cosmo_options
          else
            {}
          end
        end
      end
    end
  end
end

# frozen_string_literal: true

module Cosmo
  module Middleware
    # Wraps every job execution in a Sentry transaction. Errors reach Sentry through {ERROR_HANDLER}, which also
    # captures those outside jobs (stream batches, fetches, the scheduler). Needs +sentry-ruby+, so it is not loaded
    # by default:
    #
    #   require "cosmo/middleware/sentry"
    #
    #   Cosmo.configure do |config|
    #     config.server_middleware { |chain| chain.add Cosmo::Middleware::Sentry }
    #     config.error_handlers << Cosmo::Middleware::Sentry::ERROR_HANDLER
    #   end
    class Sentry
      # Starts every transaction name.
      NAME_PREFIX = "Cosmonats"
      # The transaction's operation.
      OP_NAME = "queue.cosmonats"
      # The transaction's origin.
      SPAN_ORIGIN = "auto.queue.cosmonats"
      # The status of a job that succeeded.
      STATUS_OK = 200
      # The status of a job that failed.
      STATUS_FAIL = 500

      # Sends errors to Sentry. Add it to +config.error_handlers+.
      ERROR_HANDLER = lambda do |error, context|
        next unless ::Sentry.initialized?

        ::Sentry.capture_exception(error, contexts: { cosmonats: context }, hint: { background: true, integration: "cosmonats" })
      end

      # Runs the job inside a Sentry transaction named after its class, with status 200 on success and 500 on failure.
      # Passes straight through while Sentry isn't initialized.
      #
      # @param _job [Cosmo::Job, nil] nil when this worker can't load the job's class
      # @param data [Hash]
      # @param message [NATS::Msg]
      # @yieldreturn [Object] the job's result
      # @return [Object] the block's result
      def call(_job, data, message)
        return yield unless ::Sentry.initialized?

        scope = ::Sentry.get_current_scope
        transaction_name = "#{NAME_PREFIX}/#{data[:class]}"
        scope.set_transaction_name(transaction_name, source: :task)
        transaction = ::Sentry.start_transaction(
          name: scope.transaction_name,
          source: scope.transaction_source,
          op: OP_NAME,
          origin: SPAN_ORIGIN
        )
        transaction&.set_data("messaging.message.id", data[:jid])
        transaction&.set_data("messaging.destination.name", "#{message.metadata.stream}:#{message.subject}")
        transaction&.set_data("messaging.message.retry.count", data[:retry] || 0)

        begin
          result = yield
          transaction&.set_http_status(STATUS_OK)
          transaction&.finish
          result
        rescue StandardError
          transaction&.set_http_status(STATUS_FAIL)
          transaction&.finish
          raise
        end
      end
    end
  end
end

# frozen_string_literal: true

require "timeout"

module Cosmo
  module Middleware
    # Enforces a job class's +limit:+ option: a concurrency slot per key, requeueing the job while every slot is
    # taken, and the +duration+ timeout. Jobs without +limit:+ pass straight through. It runs first in the chain,
    # so a requeued job never reaches the stats or user middleware.
    class Limit
      # Raised into the job thread when its duration runs out. It is not a StandardError, so job code rescuing
      # Timeout::Error or StandardError can't swallow it, and it is told apart from a Timeout::Error raised by the
      # job's own code.
      class Expired < Exception; end # rubocop:disable Lint/InheritException

      # Runs the job holding one of its class's concurrency slots and within its +duration+, releasing the slot
      # afterward. Jobs without +limit:+ run as they are.
      #
      # @param job [Cosmo::Job, nil] nil when this worker can't load the job's class
      # @param data [Hash]
      # @param _message [NATS::Msg]
      # @yieldreturn [Object] the job's result
      # @return [Object] the block's result
      # @raise [Job::Requeue] while every concurrency slot is taken
      def call(job, data, _message, &)
        limit = job.class.default_options[:limit] if job
        return yield unless limit

        slot = acquire(job.class, data)
        timeout(limit[:duration], &)
      ensure
        Job::Limit.instance.release(slot) if slot
      end

      private

      def acquire(job_class, data)
        options = job_class.concurrency_options
        return unless options

        key = job_class.concurrency_key(data[:args])
        slot = Job::Limit.instance.acquire(key, jid: data[:jid], limit: options[:limit], duration: options[:duration])
        raise Job::Requeue, options[:retry_in] unless slot

        slot
      rescue NATS::Error => e
        Logger.error e
        Cosmo.handle_error(e, { source: :limit, class: job_class.name, jid: data[:jid] })
        raise Job::Requeue
      end

      def timeout(duration, &)
        return yield unless duration

        seconds = duration.to_i
        Timeout.timeout(seconds, Expired, &)
      rescue Expired
        raise JobTimeoutError, seconds
      end
    end
  end
end

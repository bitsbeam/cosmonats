# frozen_string_literal: true

require "timeout"
require "cosmo/api/cron/entry"

module Cosmo
  module Job
    # Pulls jobs from their streams, runs them, and retries, dead-letters or resumes them.
    class Processor < ::Cosmo::Processor
      # Headers the scheduler consumes rather than forwards. The +X-+ ones address the dispatch
      # itself or, like +X-File+, only mark the cron template, and NATS sets
      # +Nats-Scheduler+/+Nats-Schedule-Next+ on a message it fires and rejects a publish that carries them back.
      DISPATCH_HEADERS = ["X-Stream", "X-Subject", "X-Execute-At", NATS::JetStream::Header::EXPECTED_STREAM,
                          NATS::JetStream::Header::SCHEDULER, NATS::JetStream::Header::SCHEDULE_NEXT,
                          API::Cron::Entry::FILE_HEADER].freeze
      # The most bytes of a job's arguments the web UI's running list shows.
      ARGS_LIMIT = 256
      # How many times a finished job tries to tell its batch.
      NOTIFY_ATTEMPTS = 5
      # Seconds before the first retry of telling the batch, doubled after each try.
      NOTIFY_DELAY = 1

      # Checks the CLI's stream options before the worker starts, so a typo fails at boot.
      #
      # @param options [Hash] the CLI options
      # @return [void]
      # @raise [UnknownJobStreamError] when --streams/--stream or COSMO_JOBS_STREAMS names an unconfigured stream
      def self.validate_options!(options)
        StreamFilter.from(options[:streams]).validate!
      end

      # Lists the streams this worker pulls from, for the heartbeat and the web UI's Processes page.
      #
      # @return [Array<String>] job streams pulled from, plus +scheduled+ when dispatching scheduled jobs
      def subscriptions
        names = @consumers.map { |(_, config, _)| config[:stream].to_s }.uniq
        names << StreamFilter::SCHEDULED.to_s if scheduler? && scheduled_config
        names
      end

      # Lists the jobs this worker runs right now, for the heartbeat that feeds the web UI's Busy tab.
      #
      # @return [Array<Hash>] the jobs running right now, each with its +:jid+, +:class+, +:args+ (cut to
      #   ARGS_LIMIT bytes), +:retry+, +:stream+, delivery attempt as +:delivery+ and +:started_at+
      def jobs
        @in_flight.each_pair.flat_map do |thread, messages|
          started_at = @started_at[thread]
          messages.map { job_entry(_1, started_at) }
        end
      end

      private

      def job_entry(message, started_at)
        data = Utils::Json.parse(message.data) || {}
        meta = message.metadata
        { jid: data[:jid], class: data[:class], args: capped_args(data[:args]), retry: data[:retry],
          stream: meta.stream, delivery: meta.num_delivered, started_at: }
      end

      def capped_args(args)
        json = Utils::Json.dump(args)
        json.bytesize > ARGS_LIMIT ? "#{json.byteslice(0, ARGS_LIMIT).scrub("")}…" : args
      end

      def setup
        filter = StreamFilter.from(@options[:streams]).validate!

        # Initialize singletons before starting to process messages
        API::Stats::Totals.instance
        Limit.instance
        Config.server_middleware

        jobs_config = Config.dig(:consumers, :jobs)
        jobs_config&.each do |stream_name, config|
          next if stream_name == StreamFilter::SCHEDULED # scheduled jobs are handled in schedule_loop
          next unless filter.include?(stream_name)

          lanes = config[:lanes] ? Array(0...config[:lanes]) : [nil]
          lanes.each { |lane| @consumers << subscribe(stream_name, config, lane) }
        rescue NATS::JetStream::Error::NotFound
          Logger.warn "stream #{stream_name} does not exist, skipping it (run `cosmo --setup` to create it)"
        end

        log_subscriptions
      end

      def log_subscriptions
        return if @consumers.empty?

        names = @consumers.map { |(_, config, _)| config[:consumer] }
        names << consumer_name(StreamFilter::SCHEDULED) if scheduler? && scheduled_config
        Logger.info "subscribed: #{names.join(", ")}#{" (scheduler off)" unless scheduler?}"
      end

      def scheduled_config
        Services.scheduled_consumer
      end

      def schedule_loop # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength, Metrics/AbcSize
        config = scheduled_config
        return unless config

        subscription, = subscribe(StreamFilter::SCHEDULED, config)
        while running?
          break unless running?

          now = Time.now.to_i
          timeout = ENV.fetch("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT", 5).to_f
          messages = fetch(subscription, batch_size: 100, timeout:)
          messages&.each do |message|
            headers = message.header.except(*DISPATCH_HEADERS)
            stream, subject, execute_at = message.header.values_at("X-Stream", "X-Subject", "X-Execute-At")
            scheduler = message.header[NATS::JetStream::Header::SCHEDULER]
            cron = scheduler&.start_with?("#{API::Cron::Entry::SUBJECT_PREFIX}.")
            if scheduler
              headers["X-Scheduled-By"] = scheduler if cron
              headers["X-Enqueued-At"] = message.metadata.timestamp.to_f.to_s
            end
            execute_at = execute_at.to_i

            if now >= execute_at
              data, jid = dispatch_payload(message.data, cron)
              client.publish(Lane.route(stream, subject, jid), data, header: headers, stream:)
              message.ack
            else
              message.nak(delay: Config.to_ns(execute_at - now))
            end
          rescue StandardError => e
            # A transient failure here (e.g. a JetStream publish timeout) must not be allowed
            # to escape #each and kill this thread — schedule_loop only runs once per processor,
            # so an unhandled exception would silently stop all future scheduled-job dispatch.
            Logger.error e
            Cosmo.handle_error(e, { source: :scheduler, subject: message.subject })
            message.nak rescue nil
          end

          break unless running?
        end
      end

      # A cron firing is a copy of its schedule's template, jid included, so it gets a jid of its own here.
      def dispatch_payload(data, cron)
        body = Utils::Json.parse(data) or return [data, nil]
        return [data, body[:jid]] unless cron

        jid = SecureRandom.hex(12)
        [Utils::Json.dump(body.merge(jid:)), jid]
      end

      def process(messages, _) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        message = messages.first
        Logger.debug "received messages #{messages.inspect}"
        data = Utils::Json.parse(message.data)
        return reject_message(message, ArgumentError.new("malformed payload")) unless data

        begin
          sw = stopwatch
          Logger.with(jid: data[:jid])
          Logger.info "start"

          worker_class = Utils::String.safe_constantize(data[:class])
          instance = build_worker(worker_class, data, message) if worker_class
          Config.server_middleware.invoke(instance, data, message) do
            perform_job(instance, data: data, message: message)
          end
          if waiting?(instance)
            Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "wait[#{instance.continuation.wait.except(:token, :step).keys.join(",")}]" }
            return park(worker_class, message, data, instance.continuation)
          end
          if interrupted?(instance)
            Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "resume[stopping]" }
            return resume(worker_class, message, data, instance.continuation)
          end

          message.ack
          consume_signals(data, instance.continuation) if instance.is_a?(Continuable)
          notify_batch(data, success: true)
          Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "done" }
        rescue Requeue => e
          message.nak(delay: Config.to_ns(e.delay))
          Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "requeue[#{e.delay}s]" }
        rescue NATS::JetStream::Error::MsgAlreadyAckd
          Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "released[shutdown]" }
        rescue Timeout::Error, JobTimeoutError => e
          Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "fail[timeout]" }
          Cosmo.handle_error(e, error_context(message, data))
          handle_failure(worker_class, message, data, e)
        rescue StandardError => e
          Logger.debug e
          resumes = advanced?(instance)
          Logger.with(elapsed: sw.elapsed_seconds) { Logger.info resumes ? "resume[error]" : "fail[error]" }
          Cosmo.handle_error(e, error_context(message, data))
          if resumes
            resume(worker_class, message, data, instance.continuation, delay: Continuable::RESUME_DELAY)
          else
            handle_failure(worker_class, message, data, e)
          end
        rescue Exception => e # rubocop:disable Lint/RescueException
          Logger.with(elapsed: sw.elapsed_seconds) { Logger.info "fail[exception]" }
          settle_exception(worker_class, message, data, e)
          raise
        end
      ensure
        Logger.without(:jid)
        Logger.debug "processed message #{message.inspect}"
      end

      # An exception that isn't a StandardError, e.g. SystemStackError, still ends the job's attempt: it is retried or
      # given up on like any failure, before the exception goes on to end the pool's thread.
      def settle_exception(worker_class, message, data, exception)
        Cosmo.handle_error(exception, error_context(message, data))
        handle_failure(worker_class, message, data, exception)
      rescue NATS::JetStream::Error::MsgAlreadyAckd
        Logger.info "released[shutdown]"
      end

      def build_worker(worker_class, data, message)
        worker_class.new.tap do |worker|
          worker.jid = data[:jid]
          worker.enqueued_at = enqueued_at(message)
          worker.attempt = attempt(message, data)
          worker.scheduled_by = scheduled_by(message)
          worker.batch_id = data[:batch_id]
          worker.continuation = continuation(data) if worker.is_a?(Continuable)
        end
      end

      # The job's attempt: its deliveries, plus the failed runs of a resumed {Continuable} job before this message.
      def attempt(message, data)
        data.dig(:continuation, :failures).to_i + message.metadata.num_delivered
      end

      def continuation(data)
        Continuable::Continuation.new(data[:continuation], stopping: -> { stopping? }, jid: data[:jid], waits: Continuable.waits)
      end

      def stopping?
        !running? || quiet?
      end

      def waiting?(instance)
        instance.is_a?(Continuable) && instance.continuation.waiting?
      end

      # Deletes the signals the job received in steps it finished, now that its message is settled.
      def consume_signals(data, continuation)
        return if continuation.consumed.empty?

        Continuable.waits.consume(data[:jid], continuation.consumed)
      rescue StandardError => e
        Logger.error e
      end

      # Keeps a {Continuable} job that waits, see {Continuable.park}, and acks its message. It stays in its batch.
      def park(worker_class, message, data, continuation)
        state = continuation.state(failures: attempt(message, data) - 1)
        options = { stream: message.metadata.stream, subject: message.subject, retry: data[:retry], dead: data[:dead],
                    batch_id: data[:batch_id] }.compact
        Continuable.park(data[:jid], { class: data[:class], args: data[:args], options:, continuation: state,
                                       wait: continuation.wait, parked_at: Time.now.to_i })
        message.ack
        consume_signals(data, continuation)
      rescue NATS::JetStream::Error::MsgAlreadyAckd
        Logger.info "released[shutdown]"
      rescue StandardError => e
        Logger.error e
        Cosmo.handle_error(e, error_context(message, data))
        handle_failure(worker_class, message, data, e)
      end

      def interrupted?(instance)
        instance.is_a?(Continuable) && instance.continuation.interrupted?
      end

      def advanced?(instance)
        instance.is_a?(Continuable) && instance.continuation.advanced?
      end

      # Publishes a {Continuable} job again with its progress, as the same job: same jid, stream, subject (so lane) and
      # batch, which it doesn't join again, and acks its message. The dedup id is the jid and the message's sequence, so
      # a redelivered message can't resume twice. After an error it waits +delay+ seconds, unless
      # scheduling is off. Past its class's resumptions it is given up on instead.
      def resume(worker_class, message, data, continuation, delay: nil)
        state = continuation.state(failures: attempt(message, data) - 1, resumptions: continuation.resumptions + 1)
        data = data.merge(continuation: state)
        limit = Continuable.resumptions(worker_class)
        return give_up(message, data, ResumeLimitError.new(limit)) if state[:resumptions] > limit

        options = { jid: data[:jid], msg_id: "#{data[:jid]}-#{message.metadata.sequence.stream}", stream: message.metadata.stream,
                    subject: message.subject, retry: data[:retry], dead: data[:dead], batch_id: data[:batch_id], continuation: state }
        options[:in] = delay if delay && Config.scheduled.enabled
        job = Data.new(data[:class], data[:args], options)
        Enqueuer.publish(job, job.as_json)
        message.ack
        consume_signals(data, continuation)
      rescue NATS::JetStream::Error::MsgAlreadyAckd
        Logger.info "released[shutdown]"
      rescue StandardError => e
        Logger.error e
        Cosmo.handle_error(e, error_context(message, data))
        handle_failure(worker_class, message, data, e)
      end

      def handle_failure(worker_class, message, data, exception) # rubocop:disable Naming/PredicateMethod
        current_attempt = attempt(message, data)
        desired_retries = data[:retry].to_i + 1
        capped_at = deliver_cap(message.metadata.stream, desired_retries)

        if current_attempt < desired_retries && (capped_at.nil? || message.metadata.num_delivered < capped_at)
          nak_message(worker_class, message, data, current_attempt, exception)
          return false
        end

        warn_capped(message, data, capped_at) if capped_at
        give_up(message, data, exception)
        true
      end

      def give_up(message, data, exception)
        data[:dead] ? move_message(message, data, exception) : drop_message(message, data)
        notify_batch(data, success: false)
      end

      # A job still running when the shutdown timed out counts as a failed attempt: it's retried after the
      # usual delay, or moved to the DLQ (dropped when +dead+ is off) once it has no attempts left.
      def abandon(message)
        data = Utils::Json.parse(message.data)
        return super unless data

        API::Stats::Totals.instance.increment(:failed)
        handle_failure(Utils::String.safe_constantize(data[:class]), message, data, JobInterruptedError.new)
      end

      def notify_batch(data, success:)
        return unless data[:batch_id]

        attempt = 0
        begin
          Batch.notify(data[:batch_id], data[:jid], success: success)
        rescue NATS::IO::Timeout => e
          attempt += 1
          return report_unnotified(data, e) if attempt >= NOTIFY_ATTEMPTS

          sleep(NOTIFY_DELAY * (2**(attempt - 1)))
          retry
        end
      end

      # The job's message is acked by now, so its batch can't be told again by a redelivery: log which batch
      # keeps a slot for it, instead of failing a job that already finished.
      def report_unnotified(data, error)
        Logger.error "batch #{data[:batch_id]} was not told job #{data[:jid]} finished, #{error.class}: #{error.message}"
        Cosmo.handle_error(error, { source: :batch, class: data[:class], jid: data[:jid], batch_id: data[:batch_id] })
      end

      # The message is NAK'd with an explicit delay (default backoff, or the job class's own +retry_in+ handler).
      def nak_message(worker_class, message, data, current_attempt, exception)
        message.nak(delay: Config.to_ns(retry_delay(worker_class, data, current_attempt, exception)))
      end

      def warn_capped(message, data, capped_at)
        consumer_name = consumer_entry(message.metadata.stream)&.dig(1, :consumer)
        Logger.warn "#{data[:class]} configured retry: #{data[:retry]} exceeds max_deliver: #{capped_at} " \
                    "on #{consumer_name}; giving up early to avoid a stranded message"
      end

      # Returns the consumer's configured +max_deliver+ when it's lower than the job's own configured
      # retry count (so we should give up a bit early instead of NAK'ing into a redelivery that'll never
      # come), or +nil+ when the job's own retry count is already the binding constraint.
      def deliver_cap(stream_name, desired_retries)
        max_deliver = consumer_entry(stream_name)&.dig(1, :max_deliver).to_i
        max_deliver if max_deliver.positive? && max_deliver < desired_retries
      end

      def consumer_entry(stream_name)
        @consumers.find { |(_, config, _)| config[:stream].to_s == stream_name.to_s }
      end

      def retry_delay(worker_class, data, current_attempt, exception)
        handler = worker_class&.retry_in(data)
        return default_retry_delay(current_attempt) unless handler

        delay = handler.call(current_attempt, exception)
        delay.is_a?(Numeric) && delay.positive? ? delay : default_retry_delay(current_attempt)
      rescue StandardError => e
        Logger.error e
        Cosmo.handle_error(e, { source: :retry_in, class: data[:class], jid: data[:jid] })
        default_retry_delay(current_attempt)
      end

      def default_retry_delay(current_attempt)
        (current_attempt**4) + 15
      end

      def subscribe(stream_name, config, lane = nil)
        config = config.dup
        config[:batch_size] = 1
        config[:stream] = stream_name
        config[:consumer] = consumer_name(stream_name, lane)
        config[:subject] = Lane.filter(stream_name, lane) if lane
        consumer_config = config.except(:subject, :priority, :stream, :batch_size, :consumer, :lanes)
        subscription = client.subscribe(config[:subject], config[:consumer], consumer_config)
        [subscription, config, nil]
      end

      def drop_message(message, data)
        message.term
        Logger.debug "job dropped #{data&.dig(:jid)}"
      end

      # Logs why a message can't be processed at all and parks it in the DLQ.
      def reject_message(message, error)
        Logger.error error
        Cosmo.handle_error(error, error_context(message, nil, source: :reject))
        API::Stats::Totals.instance.increment(:failed)
        move_message(message, nil, error)
      end

      def error_context(message, data, source: :job)
        meta = message.metadata
        { source:, stream: meta.stream, subject: message.subject, attempt: attempt(message, Hash(data)) }.merge(Hash(data))
      end

      def move_message(message, data = nil, exception = nil)
        return drop_message(message, data) unless Config.dead.enabled

        klass = data ? Utils::String.underscore(data[:class]) : "default"
        headers = { "X-Stream" => message.metadata.stream, "X-Subject" => message.subject }
        headers.merge!(Failure.headers(exception)) if exception
        Client.instance.publish("jobs.dead.#{klass}", dead_payload(message, data), header: headers)
        message.ack
        Logger.debug "job moved #{data&.dig(:jid)} to DLQ"
      end

      # A {Continuable} job keeps its progress in the dead stream, but not its counts, so retrying it starts afresh.
      def dead_payload(message, data)
        return message.data unless data&.dig(:continuation)

        Utils::Json.dump(data.merge(continuation: data[:continuation].except(:failures, :resumptions)))
      end

      def scheduler?
        @options.fetch(:scheduler, true)
      end

      # +Nats-Scheduler+ on a message NATS fired directly into a job stream, and +X-Scheduled-By+
      # on one the scheduler dispatched onward, which may not carry the reserved header.
      def scheduled_by(message)
        header = message.header or return

        header["X-Scheduled-By"] || header[NATS::JetStream::Header::SCHEDULER]
      end

      # A cron message is enqueued when NATS fires it, not when the scheduler dispatches it on, so
      # the firing forwards its own timestamp in +X-Enqueued-At+ to survive the re-publish.
      def enqueued_at(message)
        forwarded = message.header&.dig("X-Enqueued-At")

        forwarded ? Time.at(forwarded.to_f) : message.metadata.timestamp
      end

      # Durable and per stream (or lane), so every process pulls from the same consumer and shares the work.
      def consumer_name(stream_name, lane = nil)
        lane ? "consumer-#{stream_name}-#{Lane.name(lane)}" : "consumer-#{stream_name}"
      end

      # A stream's priority weighs the stream, whatever its number of lanes, and each pick of it takes its next lane.
      def consumers
        @lanes ||= @consumers.group_by { |(_, c, _)| c[:stream] }
        @weights ||= @lanes.flat_map { |s, lanes| [s] * [lanes.first[1][:priority].to_i, 1].max }
        @weights.shuffle.map { |s| next_lane(@lanes[s]) }
      end

      # Skips the lanes backing off on empty fetches, so the stream keeps its share while only some lanes have jobs.
      def next_lane(lanes)
        index = lanes.index { |(_, c, _)| !backing_off?(c) } || 0
        lanes.rotate!(index + 1).last
      end

      def backing_off?(config)
        _, wake_at = consumer_state[backoff_key(config)]
        wake_at && Time.now < wake_at
      end

      def backoff_key(config)
        config[:consumer]
      end

      def fetch_subjects(config)
        config[:subject]
      end

      def fetch_timeout(_config)
        ENV.fetch("COSMO_JOBS_FETCH_TIMEOUT", 0.1).to_f
      end

      # @param job_instance [Cosmo::Job, nil] nil when this worker can't load the job's class
      # @param data [Hash]
      # @param message [NATS::Msg]
      # @return [Object] what the job's +perform+ returns
      # @raise [JobClassNotFoundError] when +job_instance+ is nil
      #
      # rubocop:disable-next Lint/UnusedMethodArgument
      def perform_job(job_instance, data:, message:)
        raise JobClassNotFoundError, data[:class] unless job_instance

        job_instance.perform(*data[:args])
      end
    end
  end
end

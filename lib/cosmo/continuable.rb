# frozen_string_literal: true

require "cosmo/continuable/step"
require "cosmo/continuable/continuation"
require "cosmo/continuable/wake"

module Cosmo
  # Lets a long job stop partway and later resume where it stopped, as the same job: same jid, stream, lane and batch.
  # Its +perform+ is split into steps, and a step that walks a list keeps a cursor:
  #
  #   class ImportOrdersJob
  #     include Cosmo::Job
  #     include Cosmo::Continuable
  #
  #     def perform(account_id)
  #       @account = Account.find(account_id)
  #
  #       step :download
  #       step :import, start: 0
  #       step :notify
  #     end
  #
  #     def download
  #       @account.download_files
  #     end
  #
  #     def import(step)
  #       @account.orders.where("id > ?", step.cursor).order(:id).each do |order|
  #         order.import!
  #         step.set!(order.id)
  #       end
  #     end
  #
  #     def notify
  #       ImportMailer.finished(@account).deliver_later
  #     end
  #   end
  #
  # A job stops only at a checkpoint (before every step but the first, and in {Step#set!}, {Step#advance!} and
  # {Step#checkpoint!}), and only while its worker is shutting down or quiet. It is then published again with its
  # progress and the steps it finished are skipped. An error after the job made progress resumes it the same way after
  # {RESUME_DELAY} seconds; an error before that is retried as usual, and +retry:+ counts failures over the whole job.
  # Past its +resumptions:+ (default {RESUMPTIONS}) the job is given up on, so one that keeps failing a little further on
  # never loops forever.
  #
  # Work between two checkpoints may run twice, so steps must be safe to repeat.
  #
  # A step can also make the job wait, without holding a worker thread: +step :name, in:+ or +at:+ waits for a time
  # before the step, {#await} waits for a signal sent with {.signal}, and {#fan_out} in a step waits for the jobs it
  # enqueued once the step finishes. The waiting job is kept in the +_cosmowaits+ bucket ({API::Waits}) and published
  # again when its time comes, its signal arrives, or its jobs finish. Waiting doesn't count as resuming.
  module Continuable
    # How many times a job resumes before it is given up on, unless its class sets +resumptions:+.
    RESUMPTIONS = 100

    # Seconds a job waits before it resumes after an error.
    RESUME_DELAY = 5

    # Sets up a job class to run in steps: wraps its +perform+ so a checkpoint or a wait can stop it.
    #
    # @param base [Class] the job class
    # @return [void]
    # @raise [ArgumentError] when the class records workflows or chains
    def self.included(base)
      raise ArgumentError, "#{base} can't include both Cosmo::Workflow and Cosmo::Continuable" if base < Workflow::Starter

      base.prepend(Runner)
    end

    # A signal's name: one NATS subject token.
    SIGNAL_FORMAT = /\A[\w-]{1,64}\z/

    # Reads a job class's +resumptions:+ option, or the default {RESUMPTIONS}.
    #
    # @param klass [Class] a job class
    # @return [Integer] how many times its jobs resume before they are given up on
    def self.resumptions(klass)
      klass.default_options.fetch(:resumptions, RESUMPTIONS)
    end

    # Sends a signal to a job. The job's {#await} of the same name returns +data+, whether the job already waits for
    # it or reaches the +await+ later.
    #
    # @param jid [String] the job's id
    # @param name [Symbol, String]
    # @param data [Hash] JSON values
    # @return [Boolean] true when this call woke the job; false when it only stored the signal, for a later
    #   +await+ or one the job is reaching now, which may wake it instead
    # @raise [ArgumentError] when the name is not 1-64 letters, digits, +-+ or +_+
    def self.signal(jid, name, **data)
      name = name.to_s
      raise ArgumentError, "signal name must be 1-64 letters, digits, - or _" unless name.match?(SIGNAL_FORMAT)

      waits.signal(jid, name, data)
      record, = waits.find(jid)
      return false unless record&.dig(:wait, :signal) == name

      wake(jid, record.dig(:wait, :token), "signal")
    end

    # Keeps a job that waits, and sets up what will wake it: a timer, a callback on the batch it waits for, or the
    # signal it waits for when that was already sent.
    #
    # @param jid [String]
    # @param record [Hash] +class+, +args+, +options+ (stream, subject, retry, dead, batch_id), +continuation+ (its
    #   state) and +wait+ (see {Continuation#wait})
    # @return [void]
    # @raise [SchedulingDisabledError] when the job waits for a time while scheduling is turned off
    def self.park(jid, record)
      wait = record[:wait]
      raise SchedulingDisabledError if wait[:until] && !Config.scheduled.enabled

      waits.park(jid, record)
      if wait[:until]
        Wake.set(stream: record.dig(:options, :stream), jid: "#{jid}-wake-#{wait[:token]}")
            .perform_at(wait[:until], jid, wait[:token], wait[:signal] ? "timeout" : "time")
      end
      Batch.find(wait[:batch]).on(:complete, Wake, jid:, token: wait[:token]) if wait[:batch]
      wake(jid, wait[:token], "signal") if wait[:signal] && waits.signal_data(jid, wait[:signal])
    end

    # Publishes a waiting job again, once. Whatever wakes it first claims it, so a signal and its timeout arriving
    # together resume the job only once; a retry of the same waker finishes what it started.
    #
    # @param jid [String]
    # @param token [Integer] which wait of the job this wakes, so a timer left from an earlier wait does nothing
    # @param reason [String] +time+, +timeout+, +signal+, +batch+ or +manual+
    # @return [Boolean] whether this call published the job
    def self.wake(jid, token, reason) # rubocop:disable Naming/PredicateMethod
      record, revision = waits.find(jid)
      return false unless record && record.dig(:wait, :token) == token.to_i
      return false unless claimed?(jid, record, revision, reason)

      state = record[:continuation]
      state = state.merge(timeout: record.dig(:wait, :signal)) if reason == "timeout"
      job = Job::Data.new(record[:class], record[:args],
                          record[:options].merge(jid:, msg_id: "#{jid}-wake-#{token}", continuation: state))
      Job::Enqueuer.publish(job, job.as_json)
      waits.remove(jid)
      drop_timer(jid, record[:wait]) unless %w[time timeout].include?(reason)
      true
    end

    # Deletes the delayed {Wake} job of a wait that ended another way, so it doesn't linger in the +scheduled+ stream.
    # Best effort: a timer left behind does nothing when it fires.
    #
    # @param jid [String]
    # @param wait [Hash] see {Continuation#wait}
    # @return [void]
    def self.drop_timer(jid, wait)
      return unless wait[:until] && Config.scheduled.enabled

      subject = "#{Job::Data::SUBJECT_PREFIX}.#{Utils::String.underscore(Wake.name)}.#{jid}-wake-#{wait[:token]}"
      Client.instance.purge(Services::SCHEDULED, subject)
    rescue StandardError => e
      Logger.debug e
    end

    # Where waiting jobs and their signals are stored.
    #
    # @return [API::Waits]
    def self.waits
      API::Waits.instance
    end

    # Marks a waiting job's record as being woken, with a compare-and-set on its revision, so two wakers
    # arriving together don't both publish it. A waker that claimed it before, such as a retried {Wake}, may go on.
    #
    # @param jid [String]
    # @param record [Hash]
    # @param revision [Integer]
    # @param reason [String]
    # @return [Boolean] whether +reason+ may wake the job: it claimed the record now, or claimed it before
    def self.claimed?(jid, record, revision, reason)
      return record[:waking] == reason if record[:waking]

      waits.claim(jid, record.merge(waking: reason), revision)
    end

    # Wraps the job's +perform+ to end it quietly when a checkpoint stops it.
    module Runner
      # Runs the job's +perform+ and stops quietly when a checkpoint or a wait throws out of it.
      #
      # @param args [Array] the job's arguments
      # @return [Object] what the job's +perform+ returns, or nil when it stopped at a checkpoint
      def perform(*args)
        catch(continuation) { super }
      end
    end

    attr_writer :continuation

    # The job's progress: finished steps, the current step and its cursor, +ctx+ and the wait, if any.
    #
    # @return [Continuation] the job's progress
    def continuation
      @continuation ||= Continuation.new
    end

    # Runs a step, unless an earlier run of the job finished it. Without a block it calls the job's method of the same
    # name, given the step when it takes an argument.
    #
    # With +in:+ or +at:+ the job first waits, without holding a worker thread, then runs the step. A job resumed in
    # the step doesn't wait again.
    #
    # @param name [Symbol, String] unique in the job
    # @param start [Object] the cursor the step starts from
    # @param at [Time, Integer, nil] when the step runs
    # @param in [Numeric, nil] seconds until the step runs
    # @yieldparam step [Step]
    # @return [void]
    # @raise [InvalidStepError] when the step is nested in another, repeated, or not the one an earlier run stopped in
    # @raise [ArgumentError] without a block, when the method takes more than one argument
    # @raise [NotImplementedError] when the job runs inline and the step waits
    def step(name, start: nil, at: nil, in: nil, &block)
      delay = binding.local_variable_get(:in)
      time = at ? at.to_i : (Time.now.to_i + delay.to_i if delay)
      continuation.step(name, start:, time:, &block || step_method(name))
    end

    # Waits for a signal sent with {Continuable.signal}, without holding a worker thread. When it arrives, the job
    # resumes in the same step, which runs again from its start: code above +await+ in the step runs twice.
    #
    # @param name [Symbol, String]
    # @param timeout [Numeric, nil] seconds to wait at most; nil waits at most +config.waits.max_wait+, 30 days by
    #   default
    # @return [Hash, Symbol] the signal's data, or +:timeout+
    # @raise [InvalidStepError] outside a step
    # @raise [NotImplementedError] when the job runs inline
    def await(name, timeout: nil)
      continuation.await(name, timeout:)
    end

    # A Hash the job's steps share. It's saved in the job's message, so values set in one step are there in
    # the next, even after the job waits or resumes on another worker.
    #
    # @return [Hash] values kept between steps and across resumes: JSON values under Symbol keys, at most
    #   {Continuation::CTX_LIMIT} bytes
    def ctx
      continuation.ctx
    end

    # Ends the job here: no more steps run, and it finishes as a success.
    #
    # @return [void]
    def halt!
      continuation.halt!
    end

    # Inside a step, the step's batch is +<jid>-<step>+, and once the step finishes the job waits for the batch,
    # without holding a worker thread, before its next step. Outside a step, see {Job#fan_out}.
    #
    # @param description [String]
    # @return [Batch]
    # @raise [InvalidStepError] when the step already fanned out
    def fan_out(description: self.class.name, &)
      return super unless continuation.running?

      super.tap { |b| continuation.fanned_out(b.bid) }
    end

    private

    def fan_out_id
      continuation.running? ? "#{super}-#{continuation.step_name}" : super
    end

    def step_method(name)
      method = method(name)
      raise ArgumentError, "step method #{name} must take no argument or the step" if method.arity > 1

      method.arity.zero? ? ->(_) { method.call } : method
    end
  end
end

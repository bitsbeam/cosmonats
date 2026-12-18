# frozen_string_literal: true

require "cosmo/continuable/step"
require "cosmo/continuable/continuation"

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
  module Continuable
    # How many times a job resumes before it is given up on, unless its class sets +resumptions:+.
    RESUMPTIONS = 100

    # Seconds a job waits before it resumes after an error.
    RESUME_DELAY = 5

    # @param base [Class] the job class
    # @return [void]
    # @raise [ArgumentError] when the class records chains
    def self.included(base)
      raise ArgumentError, "#{base} can't include both Cosmo::Chain and Cosmo::Continuable" if base < Chain::Starter

      base.prepend(Runner)
    end

    # @param klass [Class] a job class
    # @return [Integer] how many times its jobs resume before they are given up on
    def self.resumptions(klass)
      klass.default_options.fetch(:resumptions, RESUMPTIONS)
    end

    # Wraps the job's +perform+ to end it quietly when a checkpoint stops it.
    module Runner
      # @param args [Array] the job's arguments
      # @return [Object] what the job's +perform+ returns, or nil when it stopped at a checkpoint
      def perform(*args)
        catch(continuation) { super }
      end
    end

    attr_writer :continuation

    # @return [Continuation] the job's progress
    def continuation
      @continuation ||= Continuation.new
    end

    # Runs a step, unless an earlier run of the job finished it. Without a block it calls the job's method of the same
    # name, given the step when it takes an argument.
    #
    # @param name [Symbol, String] unique in the job
    # @param start [Object] the cursor the step starts from
    # @yieldparam step [Step]
    # @return [void]
    # @raise [InvalidStepError] when the step is nested in another, repeated, or not the one an earlier run stopped in
    # @raise [ArgumentError] without a block, when the method takes more than one argument
    def step(name, start: nil, &block)
      continuation.step(name, start:, &block || step_method(name))
    end

    private

    def step_method(name)
      method = method(name)
      raise ArgumentError, "step method #{name} must take no argument or the step" if method.arity > 1

      method.arity.zero? ? ->(_) { method.call } : method
    end
  end
end

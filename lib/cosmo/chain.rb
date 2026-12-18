# frozen_string_literal: true

require "cosmo/chain/run"
require "cosmo/chain/advance"

module Cosmo
  # Lets a job record chains: links of jobs run one after another, each only once every job of the link before it
  # has finished, including what they fan out with {Job#fan_out}.
  #
  #   class MonthlyReportJob
  #     include Cosmo::Job
  #     include Cosmo::Chain
  #
  #     def perform(month)
  #       Account.active.find_each do |account|
  #         chain(key: account.id, description: "Report #{account.id}")
  #           .link(ImportOrdersJob, account.id, month)
  #           .link(CalculateTotalsJob, account.id)
  #           .link([RenderPdfJob, account.id], [ExportCsvJob, account.id])
  #           .on(:complete, ReportDone)
  #       end
  #     end
  #   end
  #
  # +perform+ runs once and only records: a link is a list of jobs, each a job class and its arguments. Once +perform+
  # returns, every chain it recorded starts; if it raises, none does. After that the chain moves on by itself through
  # batches, and no code of the recording job runs again.
  #
  # == How it runs on batches
  #
  # The recording job's chains sit in a batch of its own, as with {Job#fan_out}: its own id comes from the jid, nested in the
  # job's batch when it has one, so that batch only finishes once every chain has. Don't call +fan_out+ in a job that
  # records chains, as both use that batch. Each chain is a run, a batch nested in it under the chain's key, held open
  # (see {Batch#hold}) so it can't finish between two links; its meta stores the links and their jobs. A link runs in
  # a batch nested in the run, named after the link, created when the link starts. When a link's batch completes,
  # {Chain::Advance} starts the next link from the run's meta, or after the last link or a failure releases the run,
  # which then completes with the links that ran and fires the callbacks given with {Run#on}.
  #
  # A link's jobs get jids fixed by the link and their place in it, so a retried recording job or callback enqueues
  # none of them twice, and a run already created is left as it is.
  module Chain
    # A link name or a chain key ends up in batch ids and jids.
    LINK_FORMAT = /\A[\w-]+\z/

    # The most jobs a link holds: a link with more work enqueues one job that fans it out.
    LINK_LIMIT = 100

    # The most characters of the arguments a description shows.
    LABEL_LIMIT = 60

    # Makes the job start its recorded chains once +perform+ returns, by prepending {Starter}.
    #
    # @param base [Class] the job class
    # @return [void]
    # @raise [ArgumentError] when the class is a {Continuable} job
    def self.included(base)
      raise ArgumentError, "#{base} can't include both Cosmo::Chain and Cosmo::Continuable" if base < Continuable

      base.prepend(Starter)
    end

    # Describes the job that recorded the chains, for the +fan_out+ batch holding them in the web UI.
    #
    # @param klass [Class] the recording job's class
    # @param args [Array] its arguments
    # @return [String] a description such as +MonthlyReportJob(13)+, the arguments cut to {LABEL_LIMIT}
    def self.label(klass, args)
      text = args.map { |a| Utils::Json.dump(a) }.join(", ")
      text = "#{text[0, LABEL_LIMIT - 1]}…" if text.length > LABEL_LIMIT
      "#{klass.name}(#{text})"
    end

    # Starts a link: creates its batch in the run, with {Advance} as its +:complete+ callback, and enqueues its jobs.
    #
    # @param run [String] the run's batch id
    # @param link [Hash] +name+ and +jobs+, as {Run#link} records them
    # @return [void]
    def self.link(run, link)
      batch = Batch.new(bid: link[:name], parent: run)
      batch.on(:complete, Advance, run:, link: link[:name])
      base = batch.bid.tr(".", "-")
      batch.jobs(retriable: true) { link[:jobs].each_with_index { |j, i| enqueue(j, "#{base}-#{i}") } }
    end

    # Enqueues one recorded job of a link with its +set+ options and a fixed jid, so starting the link again after a
    # retry doesn't enqueue it twice.
    #
    # @param job [Hash] +class+, +args+ and +options+, as {Run#link} records them
    # @param jid [String]
    # @return [String, nil] the jid
    # @raise [Cosmo::ArgumentError] when the job's class no longer exists
    def self.enqueue(job, jid)
      klass = Utils::String.safe_constantize(job[:class])
      raise ArgumentError, "chained job class #{job[:class]} no longer exists" unless klass

      klass.set(**job[:options].to_h.transform_keys(&:to_sym), jid:).perform_async(*job[:args])
    end

    # Wraps the job's +perform+ to start the chains it recorded once it returns.
    module Starter
      # Runs the job, then starts the chains it recorded with {Chain#chain}. A job that raises starts none.
      #
      # @param args [Array] the job's arguments
      # @return [Object] what the job's +perform+ returns
      def perform(*args)
        @chain_runs = []
        result = super
        start_chains(args)
        result
      end
    end

    # Records a chain, started once +perform+ returns. Each argument is a link, as {Run#link} takes it:
    #
    #   chain [ImportOrdersJob, id], [CalculateTotalsJob, id], [[RenderPdfJob, id], [ExportCsvJob, id]]
    #
    # @param links [Array<Array>] links to add right away
    # @param key [String, Integer, nil] tells the job's chains apart, its place among them by default; pass one when
    #   the chains come from data that may change before a retry
    # @param description [String, nil] shown for the run in the web UI
    # @return [Run] add links with {Run#link} and callbacks with {Run#on}
    # @raise [Cosmo::NotImplementedError] outside a worker, as in +perform_sync+
    # @raise [Cosmo::ArgumentError] for an invalid or repeated key, or an invalid link
    def chain(*links, key: nil, description: nil)
      raise NotImplementedError, "#{self.class.name} can't chain inline: chains need workers" unless jid && @chain_runs

      key = (key || (@chain_runs.size + 1)).to_s
      raise ArgumentError, "chain key #{key} must be letters, digits, - or _" unless key.match?(LINK_FORMAT)
      raise ArgumentError, "#{self.class.name} already chains key #{key}" if @chain_runs.any? { |r| r.key == key }

      Run.new(key, description).tap do |run|
        links.each { |l| run.link(*l) }
        @chain_runs << run
      end
    end

    private

    def start_chains(args)
      return if @chain_runs.empty?

      empty = @chain_runs.find { |r| r.links.empty? }
      raise ArgumentError, "chain #{empty.key} of #{self.class.name} has no links" if empty

      fan_out(description: Chain.label(self.class, args)) { @chain_runs.each { |r| r.start(batch_of_chains) } }
    end

    def batch_of_chains = Batch.current.bid
  end
end

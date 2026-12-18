# frozen_string_literal: true

require "cosmo/chain/run"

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
  # A chain is a {Workflow} where each link is a node that runs after the one before it, so it runs the same way: a
  # run batch nested in the recording job's +fan_out+ batch, a batch per link created when the link starts, and jids
  # fixed by the link, so a retried recording job enqueues none of them twice. After a failed link the links left
  # count as skipped, and the run completes with the links that ran, firing the callbacks given with {Run#on}. A job
  # can record chains and workflows side by side, each under its own key.
  module Chain
    # Makes the job a {Workflow}, which starts its recorded chains once +perform+ returns.
    #
    # @param base [Class] the job class
    # @return [void]
    # @raise [ArgumentError] when the class is a {Continuable} job
    def self.included(base)
      base.include(Workflow)
    end

    # Records a chain, started once +perform+ returns. Each argument is a link, as {Run#link} takes it:
    #
    #   chain [ImportOrdersJob, id], [CalculateTotalsJob, id], [[RenderPdfJob, id], [ExportCsvJob, id]]
    #
    # @param links [Array<Array>] links to add right away
    # @param key [String, Integer, nil] tells the job's runs apart, its place among them by default; pass one when
    #   the chains come from data that may change before a retry
    # @param description [String, nil] shown for the run in the web UI
    # @return [Run] add links with {Run#link} and callbacks with {Run#on}
    # @raise [Cosmo::NotImplementedError] outside a worker, as in +perform_sync+
    # @raise [Cosmo::ArgumentError] for an invalid or repeated key, or an invalid link
    def chain(*links, key: nil, description: nil)
      record(Run, key, description, "chains").tap { |r| links.each { |l| r.link(*l) } }
    end
  end
end

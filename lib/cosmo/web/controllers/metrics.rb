# frozen_string_literal: true

require "cosmo/web/controllers/application"
require "cosmo/web/chart"

module Cosmo
  class Web
    module Controllers
      # The Metrics tab: runs, failures and timings per job class.
      class Metrics < Application
        # The periods to choose from, in days.
        RANGES = { 1 => "Today", 7 => "7 days", 30 => "30 days" }.freeze

        # Renders the metrics page, or 404 while metrics are disabled.
        #
        # @return [Array] the Rack response
        def index
          return not_found unless Config.metrics.enabled

          content_for :title, "Metrics"
          content_for :subtitle, "Runs, failures, execution and wait time per job class."
          ok render("metrics/index", { days:, ranges: RANGES }, layout: true)
        end

        # The chart and the table together, so the charted job stays highlighted across refreshes.
        #
        # @return [Array] the Rack response
        def _panel
          return not_found unless Config.metrics.enabled

          rows = metrics.summary(days:)
          job = charted(rows)
          chart = Chart.new(metrics.daily(job, days:)) if job && days > 1
          ok render("metrics/_panel", { rows:, job:, days:, chart: })
        end

        private

        # The requested job while it has rows in the period, the busiest one otherwise.
        def charted(rows)
          job = params["job"].to_s
          rows.any? { _1[:job] == job } ? job : rows.first&.dig(:job)
        end

        def days
          value = params["days"].to_i
          RANGES.key?(value) ? value : 7
        end

        def metrics
          API::Stats::Metrics.instance
        end
      end
    end
  end
end

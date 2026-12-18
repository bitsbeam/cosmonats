# frozen_string_literal: true

require "cosmo/web/controllers/application"

module Cosmo
  class Web
    module Controllers
      # The Crons tab: the schedules deployed in NATS, run now or delete.
      class Crons < Application
        # The filters: crons from the config file, or added at runtime.
        KINDS = { "file" => true, "runtime" => false }.freeze

        # Renders the crons page, or 404 while scheduling is disabled.
        #
        # @return [Array] the Rack response
        def index
          return not_found unless Config.scheduled.enabled

          content_for :title, "Crons"
          content_for :subtitle, "Schedules parked in NATS. NATS keeps the time."
          ok render("crons/index", { query: query }, layout: true)
        end

        # Renders the crons table, only file or runtime schedules when +kind+ asks for them.
        #
        # @return [Array] the Rack response
        def _table
          return not_found unless Config.scheduled.enabled

          ok render("crons/_table", table)
        end

        # Dispatch the job immediately, bypassing the schedule timer.
        # Expects params["subject"] = the schedule subject stored in NATS.
        #
        # @return [Array] the Rack response
        def run_now
          return not_found unless Config.scheduled.enabled

          subject = Rack::Utils.unescape(params["subject"].to_s)
          cron.run_now!(subject)
          ok flash("#{label(subject)} enqueued now")
        end

        # Purge the schedule from NATS so it stops firing.
        #
        # @return [Array] the Rack response
        def delete
          return not_found unless Config.scheduled.enabled

          subject = Rack::Utils.unescape(params["subject"].to_s)
          cron.delete!(subject)
          ok render("crons/_table", table) + flash("#{label(subject)} deleted")
        end

        private

        def cron
          @cron ||= API::Cron.instance
        end

        def kind
          params["kind"] if KINDS.key?(params["kind"])
        end

        def query
          { kind: kind }.compact
        end

        def table
          all = cron.all
          shown = kind ? all.select { _1[:file] == KINDS[kind] } : all
          counts = { "file" => all.count { _1[:file] }, "runtime" => all.count { !_1[:file] } }
          { groups: shown.group_by { _1[:stream] }, kind:, query:, total: all.size, counts: }
        end

        # "cosmo.cron.default.report_job.monthly" → "monthly", "cosmo.cron.default.report_job" → "report_job"
        def label(subject)
          parts = subject.split(".")
          parts.size > 4 ? parts.drop(4).join(".") : parts.last
        end
      end
    end
  end
end

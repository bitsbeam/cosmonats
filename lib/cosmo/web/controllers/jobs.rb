# frozen_string_literal: true

require "cosmo/web/controllers/application"

module Cosmo
  class Web
    module Controllers
      # The Jobs tab: busy, enqueued, scheduled, waiting and dead jobs, and what you can do to them.
      class Jobs < Application
        # What an underscored class name can be inside a subject, with no wildcard or token separator to widen a purge.
        CLASS_TOKEN = /\A[a-z0-9_-]+\z/

        # Renders the jobs page on the busy tab.
        #
        # @return [Array] the Rack response
        def index
          tab("busy")
        end

        # Renders the busy tab.
        #
        # @return [Array] the Rack response
        def busy
          tab("busy")
        end

        # Renders the enqueued tab.
        #
        # @return [Array] the Rack response
        def enqueued
          tab("enqueued")
        end

        # Renders the scheduled tab, or 404 while scheduling is disabled.
        #
        # @return [Array] the Rack response
        def scheduled
          return not_found unless Config.scheduled.enabled

          tab("scheduled")
        end

        # Renders the waiting tab: {Continuable} jobs waiting for a time, a signal or the jobs they fanned out.
        #
        # @return [Array] the Rack response
        def waiting
          tab("waiting")
        end

        # Publishes a waiting job again now, as if what it waits for had come.
        #
        # @return [Array] the Rack response
        def resume_waiting
          jid = waiting_jid or return not_found

          resumed = API::Waits.instance.resume(jid)
          ok panel("waiting") + flash(resumed ? "Job #{jid} resumed" : "Job #{jid} no longer waits")
        end

        # Sends the signal a waiting job awaits, with no data.
        #
        # @return [Array] the Rack response
        def signal_waiting
          jid = waiting_jid or return not_found

          sent = API::Waits.instance.signal!(jid)
          ok panel("waiting") + flash(sent ? "Signal sent to job #{jid}" : "Job #{jid} no longer waits for a signal")
        end

        # Drops a waiting job, so it never runs again. Its batch counts it as failed.
        #
        # @return [Array] the Rack response
        def cancel_waiting
          jid = waiting_jid or return not_found

          cancelled = API::Waits.instance.cancel(jid)
          ok panel("waiting") + flash(cancelled ? "Job #{jid} cancelled" : "Job #{jid} no longer waits")
        end

        # Renders the dead tab, or 404 while the dead stream is disabled.
        #
        # @return [Array] the Rack response
        def dead
          return not_found unless Config.dead.enabled

          tab("dead")
        end

        # Renders the queues table.
        #
        # @return [Array] the Rack response
        def _queues
          ok render("jobs/_queues", { queues: API::Stats.queues, compact: params["compact"].to_s == "1" })
        end

        # Sends a dead job back to its stream.
        #
        # @return [Array] the Rack response
        def retry
          return not_found unless Config.dead.enabled

          seq = path.split("/").last.to_i
          API::Stream.new("dead").retry(seq)
          ok panel("dead") + flash("Dead job ##{seq} sent back to its stream")
        end

        # Deletes a dead job.
        #
        # @return [Array] the Rack response
        def delete
          return not_found unless Config.dead.enabled

          seq = path.split("/").last.to_i
          API::Stream.new("dead").delete(seq)
          ok panel("dead") + flash("Dead job ##{seq} deleted")
        end

        # Purges every dead job.
        #
        # @return [Array] the Rack response
        def purge_dead
          return not_found unless Config.dead.enabled

          purged = Client.instance.purge("dead", nil)
          ok panel("dead") + flash("Purged #{purged} dead #{purged == 1 ? "job" : "jobs"}")
        end

        # Enqueues a scheduled job now: sends it to the stream that runs it and drops its schedule.
        #
        # @return [Array] the Rack response
        def run_scheduled
          return not_found unless Config.scheduled.enabled

          seq = path.split("/").last.to_i
          API::Stream.new("scheduled").retry(seq)
          ok panel("scheduled") + flash("Scheduled job ##{seq} enqueued now")
        end

        # Deletes a scheduled job, so it never runs. A cron schedule is not one: only the Crons tab removes those.
        #
        # @return [Array] the Rack response
        def delete_scheduled
          return not_found unless Config.scheduled.enabled

          seq = path.split("/").last.to_i
          stream = API::Stream.new("scheduled")
          stream.delete(seq) if stream.message(seq)
          ok panel("scheduled") + flash("Scheduled job ##{seq} deleted")
        end

        # Purges the delayed jobs of one class (+class+, its underscored name) or, without it, every delayed job.
        # Cron schedules and jobs already fired into +jobs.scheduled+ are not touched.
        #
        # @return [Array] the Rack response
        def purge_scheduled
          return not_found unless Config.scheduled.enabled

          name = params["class"].to_s
          return not_found unless name.empty? || name.match?(CLASS_TOKEN)

          filter = [Job::Data::SUBJECT_PREFIX, name.empty? ? nil : name, ">"].compact.join(".")
          purged = Client.instance.purge("scheduled", filter)
          scope = name.empty? ? "" : " #{name}"
          ok panel("scheduled") + flash("Purged #{purged} scheduled#{scope} #{purged == 1 ? "job" : "jobs"}")
        end

        # Removes an enqueued message from its stream and renders the enqueued tab.
        #
        # @return [Array] the Rack response
        def delete_enqueued
          seq = path.split("/").last.to_i
          stream_name = params["stream_name"]
          API::Stream.new(stream_name).delete(seq)
          ok panel("enqueued") + flash("Message ##{seq} removed from #{stream_name}")
        end

        # Purges the pending jobs of one class (+class+, its underscored name) on a job stream or, without it, every
        # pending job there. Lane subjects are covered. Jobs a worker already picked up keep running.
        #
        # @return [Array] the Rack response
        def purge_enqueued
          stream_name = params["stream_name"].to_s
          name = params["class"].to_s
          return not_found unless job_stream?(stream_name) && (name.empty? || name.match?(CLASS_TOKEN))

          purged = enqueued_filters(stream_name, name).sum { Client.instance.purge(stream_name, _1).to_i }
          scope = name.empty? ? "" : " #{name}"
          ok panel("enqueued") + flash("Purged #{purged} pending#{scope} #{purged == 1 ? "job" : "jobs"} from #{stream_name}")
        end

        private

        def job_stream?(name)
          API::Stream.jobs.any? { _1.name == name }
        end

        def enqueued_filters(stream_name, name)
          return [nil] if name.empty?

          ["jobs.#{stream_name}.#{name}", "jobs.#{stream_name}.*.#{name}"]
        end

        def tab(name)
          return ok(panel(name)) if hx_request?

          content_for :title, "Jobs"
          content_for :subtitle, "Streams, in-flight work and everything waiting its turn."
          ok render("jobs/index", { panel: panel(name) }, layout: true)
        end

        def panel(name)
          render("jobs/_panel", send("#{name}_locals").merge(tab: name, counts: counts))
        end

        def counts
          counts = { busy: API::Stats.busy, enqueued: API::Stats.enqueued }
          counts[:scheduled] = API::Stats.scheduled if Config.scheduled.enabled
          counts[:waiting] = API::Waits.instance.count
          counts[:dead] = API::Stats.dead if Config.dead.enabled
          counts
        end

        def busy_locals
          stream_sizes = API::Stats.busy_streams
          stream_name = params["stream_name"] if stream_sizes.key?(params["stream_name"])
          total = stream_name ? stream_sizes[stream_name] : stream_sizes.values.sum
          page, limit, total_pages = paginate(total, API::Registry::LIMIT)
          polling = polling?
          longest = params["order"] == "longest"
          jobs = API::Stats.running_page(page:, limit:, longest:, stream: stream_name)
          { jobs:, total:, page:, limit:, total_pages:, polling:, stream_name:, stream_sizes:,
            query: { stream_name: (Rack::Utils.escape(stream_name) if stream_name), limit:, poll: (0 unless polling),
                     order: ("longest" if longest) }.compact }
        end

        def enqueued_locals
          stream_name, stream_sizes = streams
          limit = limit(API::Stream::LIMIT)
          polling = polling?
          locals = { stream_name:, stream_sizes:, page: 1, limit:, total: 0, total_pages: 0, jobs: nil, polling:,
                     after: nil, next_after: nil,
                     query: { stream_name: Rack::Utils.escape(stream_name.to_s), limit:, poll: (0 unless polling) }.compact }
          return locals if stream_name.to_s.empty?

          stream = API::Stream.new(stream_name)
          total = stream_sizes.fetch(stream_name) { stream.total }
          total_pages = (total.to_f / limit).ceil
          page, after = enqueued_cursor(stream, total, limit, total_pages)
          jobs = stream.messages(limit: limit + 1, after: after || 0)
          next_after = jobs[limit - 1].seq.to_i if jobs.size > limit
          locals.merge(total:, total_pages:, page:, after:, jobs: jobs.first(limit), next_after:)
        end

        # A page number is turned into the cursor that starts it, a cursor into the page number it falls on.
        def enqueued_cursor(stream, total, limit, total_pages)
          last = [total_pages, 1].max
          if params["page"].to_s.match?(/\A\d+\z/)
            page = params["page"].to_i.clamp(1, last)
            return [page, (stream.cursor_after((page - 1) * limit, total:) if page > 1)]
          end

          after = params["after"].to_s[/\A\d+\z/]&.to_i
          after ? [((stream.skipped(after, total:) / limit) + 1).clamp(1, last), after] : [1, nil]
        end

        def scheduled_locals
          stored_locals("scheduled")
        end

        def waiting_locals
          waits = API::Waits.instance
          total = waits.count
          page, limit, total_pages = paginate(total, API::Waits::LIMIT)
          polling = polling?
          { jobs: waits.page(page:, limit:), total:, page:, limit:, total_pages:, polling:,
            query: { limit:, poll: (0 unless polling) }.compact }
        end

        def waiting_jid
          jid = params["jid"].to_s
          jid if jid.match?(Job::Data::JID_FORMAT)
        end

        def dead_locals
          stored_locals("dead", order: :desc)
        end

        def stored_locals(name, order: :asc)
          stream = API::Stream.new(name)
          total = stream.total
          page, limit, total_pages = paginate(total, API::Stream::LIMIT)
          polling = polling?
          { jobs: stream.messages(page:, limit:, order:), total:, page:, limit:, total_pages:, polling:,
            query: { limit:, poll: (0 unless polling) }.compact }
        end

        def polling?
          params["poll"].to_s != "0"
        end

        def paginate(total, default_limit)
          limit = limit(default_limit)
          total_pages = (total.to_f / limit).ceil
          [params["page"].to_i.clamp(1, [total_pages, 1].max), limit, total_pages]
        end

        def streams
          stream_sizes = API::Stream.jobs.to_h { [_1.name, _1.size] }
          stream_name = params.fetch("stream_name") { stream_sizes.find { |_, size| size.positive? }&.first || stream_sizes.keys.first }
          [stream_name, stream_sizes]
        end
      end
    end
  end
end

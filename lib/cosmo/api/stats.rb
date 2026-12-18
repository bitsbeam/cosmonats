# frozen_string_literal: true

require "cosmo/api/stats/totals"
require "cosmo/api/stats/processes"
require "cosmo/api/stats/jobs"
require "cosmo/api/stats/metrics"

module Cosmo
  module API
    # The dashboard's numbers: job totals, busy workers, queue sizes and metrics.
    module Stats
      module_function

      # Every number in the dashboard's top row, reading the job streams' listing once for all of them.
      #
      # @return [Hash{Symbol => Integer}] the dashboard counts: +:processed+, +:failed+, +:busy+, +:enqueued+,
      #   +:retries+, +:scheduled+ and +:dead+
      def summary
        jobs = Stream.jobs
        { processed:, failed:, busy:, enqueued: enqueued(jobs), retries: retries(jobs), scheduled:, dead: }
      end

      # Reads the success total from the +_cosmototals+ counters, which every worker bumps after each run.
      #
      # @return [Integer] jobs run successfully, ever
      def processed
        Totals.instance.processed
      end

      # Reads the failure total from the +_cosmototals+ counters; every failed attempt counts, retries included.
      #
      # @return [Integer] failed job attempts, ever
      def failed
        Totals.instance.failed
      end

      # A glance at what is running, for the Overview's running card: one small read however many jobs run.
      #
      # @param limit [Integer]
      # @return [Array<Hash>] up to +limit+ of the jobs running right now, which ones is not defined, each with the
      #   +:worker+ running it; up to Heartbeat::INTERVAL old, and missing a job shorter than that
      def running(limit)
        Jobs.instance.sample(limit)
      end

      # Lists the running jobs a page at a time, for the Busy tab.
      #
      # @param page [Integer]
      # @param limit [Integer]
      # @param stream [String, nil] only the jobs on this stream
      # @param longest [Boolean] longest running first, which reads every running job (at most once per
      #   Jobs::LONGEST_TTL) instead of only the page
      # @return [Array<Hash>] the jobs running right now on a page, in stream, worker and job id order unless
      #   +longest+, each with the +:worker+ running it; see {.busy} for how many there are
      def running_page(page:, limit:, longest: false, stream: nil)
        longest ? Jobs.instance.longest(page:, limit:, stream:) : Jobs.instance.list(page:, limit:, stream:)
      end

      # Counts the running jobs from their heartbeat entries, so the count lags up to a heartbeat behind.
      #
      # @return [Integer] jobs running right now across all workers, counted by the server
      def busy
        Jobs.instance.count
      end

      # Counts the running jobs on each stream, one server-side count per stream.
      #
      # @param streams [Array<Stream>] the job streams
      # @return [Hash{String => Integer}] the number of jobs running per stream
      def busy_streams(streams = Stream.jobs)
        streams.to_h { [_1.name, Jobs.instance.count(_1.name)] }
      end

      # Adds up the jobs waiting in the given job streams.
      #
      # @param streams [Array<Stream>] the job streams
      # @return [Integer]
      def enqueued(streams = Stream.jobs)
        streams.sum(&:size)
      end

      # Adds up the redelivered messages the given streams' consumers report, which is how the dashboard counts
      # retries.
      #
      # @param streams [Array<Stream>] the job streams
      # @return [Integer]
      def retries(streams = Stream.jobs)
        streams.sum(&:retries)
      end

      # Counts the delayed jobs and the firings not yet dispatched; cron schedule templates aren't counted.
      #
      # @return [Integer] messages in the +scheduled+ stream, 0 while scheduling is off
      def scheduled
        Config.scheduled.enabled ? Stream.new("scheduled").size : 0
      end

      # Counts the jobs that ran out of retries and were kept for a retry or delete from the web UI.
      #
      # @return [Integer] messages in the +dead+ stream, 0 while it is off
      def dead
        Config.dead.enabled ? Stream.new("dead").size : 0
      end

      # The Jobs page's queue table, sharing one stream listing and one round of busy counts across its rows.
      #
      # @return [Array<Hash>] a {.queue} row per job stream
      def queues
        streams = Stream.jobs
        busy = busy_streams(streams)
        streams.map { queue(_1, busy) }
      end

      # One row of the queue table, also rendered alone to refresh a stream's row after it is paused or resumed.
      #
      # @param stream [Stream] a job stream
      # @param busy [Hash{String => Integer}] running jobs per stream, as {.busy_streams} counts them
      # @return [Hash] the stream's +:name+, waiting messages as +:size+, running jobs as +:busy+, redeliveries as
      #   +:retries+, and whether it is +:paused+
      def queue(stream, busy = busy_streams([stream]))
        { name: stream.name, size: stream.size, busy: busy.fetch(stream.name, 0), retries: stream.retries,
          paused: stream.paused? }
      end
    end
  end
end

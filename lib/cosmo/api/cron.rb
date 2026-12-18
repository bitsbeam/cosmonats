# frozen_string_literal: true

require "securerandom"
require "cosmo/api/cron/entry"
require "cosmo/api/cron/describer"

module Cosmo
  module API
    # Web-facing API for cron schedules. Single interface for all cron NATS operations.
    #
    # Derives the schedule list entirely from NATS.
    # Whatever is deployed in NATS is exactly what appears in the UI.
    #
    # Every schedule template lives in the +scheduled+ stream, at a subject matching
    # +cosmo.cron.<target stream>.>+. NATS fires a template by publishing its body to
    # +Nats-Schedule-Target+, which has to be a subject the storing stream covers, so a firing
    # lands back in +scheduled+ and the job processor's scheduler dispatches it to the stream
    # that runs it. That confines message scheduling - and the +discard: old+ NATS demands
    # wherever scheduling is enabled - to a single stream.
    class Cron
      # The stream that holds every cron template.
      STREAM = ::Cosmo::Job::StreamFilter::SCHEDULED.to_s

      # The shared instance, used by the web UI and +cosmo --setup+.
      #
      # @return [Cron]
      def self.instance
        @instance ||= new
      end

      # Reads the deployed schedules from NATS, answering an empty list when they can't be read, so the Crons page
      # still renders.
      #
      # @return [Array<Hash>] every cron schedule currently deployed in NATS, sorted by stream, class and name
      def all
        schedules
      rescue StandardError
        []
      end

      # Publish (or replace) a schedule message in NATS.
      # @param class_name [String, nil] the job class to run
      # @param stream [String, nil] the job stream that runs it
      # @param schedule [String, nil] the cron expression or @-shortcut, see {Entry.normalize_expression}
      # @param args [Array] arguments passed to the job's +perform+
      # @param timezone [String, nil] IANA timezone name for cron expressions
      # @param name [String, Symbol, nil] disambiguates several schedules of one class
      # @return [Hash, nil] the persisted schedule as a hash, or nil on failure
      # @raise [SchedulingDisabledError] when scheduling is turned off
      def upsert!(class_name: nil, stream: nil, schedule: nil, args: [], timezone: nil, name: nil)
        raise SchedulingDisabledError unless Config.scheduled.enabled

        e = Entry.new(class_name: class_name, stream: stream, expression: schedule,
                      args: args, timezone: timezone, name: name)
        publish(e)
        build_from_nats(e.schedule_subject)
      end

      # Make NATS hold exactly the given file schedules: upsert each one tagged as a file one, then purge every other
      # file schedule, such as one dropped from the config or left under its old subject after its stream or name
      # changed. Schedules without the tag, such as ones added with {#upsert!} at runtime, are never touched.
      # @param schedules [Hash{Symbol, String => Hash}] schedule name => its +class+, +stream+, +schedule+, +args+ and
      #   +timezone+, as +setup.cron+ holds them
      # @return [Array<String>] subjects of the schedules that were purged
      # @raise [SchedulingDisabledError] when scheduling is turned off
      def sync!(schedules)
        raise SchedulingDisabledError unless Config.scheduled.enabled

        wanted = schedules.map do |name, config|
          config = config.transform_keys(&:to_sym)
          Entry.new(class_name: config[:class], stream: config[:stream], expression: config[:schedule],
                    args: config.fetch(:args, []), timezone: config[:timezone], name: name, file: true).tap { publish(_1) }
        end

        stale = stale_subjects(wanted)
        stale.each { delete!(_1) }
        stale
      end

      # Purge the schedule message from NATS (stops future firings).
      # @param subject [String]
      # @return [void]
      def delete!(subject)
        client.purge(STREAM, subject)
      rescue NATS::JetStream::Error::NotFound, NATS::IO::Timeout
        nil
      end

      # Dispatch the job immediately to the target stream, bypassing the timer.
      # @param schedule_subject [String] e.g. "cosmo.cron.default.report_job.daily"
      # @return [void]
      def run_now!(schedule_subject)
        msg = client.get_message(STREAM, subject: schedule_subject)
        return unless msg

        headers = msg.headers || {}
        body = Utils::Json.parse(msg.data) || {}
        target = headers["X-Subject"]
        return unless target && body[:class]

        jid = SecureRandom.hex(12)
        payload = Utils::Json.dump({
                                     jid:,
                                     class: body[:class],
                                     args: body[:args] || [],
                                     retry: body[:retry] || ::Cosmo::Job::Data.default_retry,
                                     dead: body[:dead].nil? ? ::Cosmo::Job::Data::DEFAULTS[:dead] : body[:dead]
                                   })
        client.publish(::Cosmo::Job::Lane.route(headers["X-Stream"], target, jid), payload, stream: headers["X-Stream"])
      rescue NATS::JetStream::Error::NotFound
        nil
      end

      private

      def client
        @client ||= Client.instance
      end

      def publish(entry)
        client.publish(entry.schedule_subject, entry.job_payload, stream: STREAM, header: entry.headers, schedule: entry.schedule)
      end

      def deployed
        client.last_messages(STREAM, ["#{Entry::SUBJECT_PREFIX}.>"])
      end

      def stale_subjects(wanted)
        subjects = wanted.map(&:schedule_subject)
        schedules.filter_map { |s| s[:schedule_subject] if s[:file] && !subjects.include?(s[:schedule_subject]) }
      end

      def schedules
        deployed.filter_map { |subject, msg| build(subject, msg.header, msg.data) }
                .sort_by { [_1[:stream].to_s, _1[:class].to_s, _1[:name].to_s] }
      end

      def build_from_nats(subject)
        msg = client.get_message(STREAM, subject: subject)
        build(subject, msg.headers, msg.data) if msg
      rescue StandardError
        nil
      end

      def build(subject, headers, data)
        headers ||= {}
        body = Utils::Json.parse(data) || {}

        {
          class: body[:class],
          stream: headers["X-Stream"],
          schedule: headers[NATS::JetStream::Header::SCHEDULE],
          timezone: headers[NATS::JetStream::Header::SCHEDULE_TIME_ZONE],
          args: body[:args] || [],
          name: name_from_subject(subject),
          schedule_subject: subject,
          dispatch_subject: headers["X-Subject"],
          registry_key: subject.split(".").drop(2).join("/"),
          file: headers[Entry::FILE_HEADER] == "1"
        }
      rescue StandardError
        nil
      end

      # "cosmo.cron.default.report_job"         → nil
      # "cosmo.cron.default.report_job.monthly" → "monthly"
      def name_from_subject(subject)
        parts = subject.to_s.split(".")
        parts.length > 4 ? parts.drop(4).join(".") : nil
      end
    end
  end
end

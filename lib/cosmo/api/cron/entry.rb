# frozen_string_literal: true

require "securerandom"
require "json"

module Cosmo
  module API
    class Cron
      # Value object representing a single cron schedule entry.
      # Each schedule maps one job class (and optional args) to a NATS 2.14 message schedule.
      #
      # NATS 2.14 message scheduling uses a 6-field cron format:
      #   second minute hour day-of-month month day-of-week
      #
      # @-shortcuts (@daily, @every 5m, @at ...) are passed through unchanged —
      # the server understands them natively. Plain 5-field UNIX cron expressions
      # need a seconds field prepended to become valid 6-field expressions.
      #
      #   "0 9 * * 1-5"  →  "0 0 9 * * 1-5"   (at 09:00 on weekdays)
      #   "@daily"        →  "@daily"            (unchanged)
      class Entry
        # Where cron templates live in the +scheduled+ stream.
        SUBJECT_PREFIX = "cosmo.cron"
        # Marks a schedule written by +cosmo --setup+ from +setup.cron+, the only kind {Cron#sync!} may remove.
        FILE_HEADER = "X-File"

        # Prepends the seconds field to a 5-field cron expression, leaving @-shortcuts and 6-field ones as they are.
        #
        # @param expr [String, nil]
        # @return [String]
        def self.normalize_expression(expr)
          str = expr.to_s.strip
          return str if str.start_with?("@")

          fields = str.split
          fields.size == 5 ? "0 #{str}" : str
        end

        attr_reader :class_name, :stream, :expression, :args, :timezone, :name, :file

        # Builds a schedule entry, adding the seconds field to a 5-field +expression+.
        #
        # @param class_name [String] Fully-qualified Ruby class name (e.g. "ReportJob")
        # @param stream     [String] Target job stream name (e.g. "default")
        # @param expression [String] NATS schedule expression (@daily, @every 5m, "0 0 9 * * 1-5", etc.)
        # @param args       [Array]  Arguments passed to the job's +perform+ method
        # @param timezone   [String, nil] IANA timezone name (e.g. "America/New_York"). Cron expressions only.
        # @param name       [String, Symbol, nil] Disambiguates multiple schedules on the same class.
        # @param file       [Boolean] Whether it comes from +setup.cron+ rather than {Cron#upsert!} at runtime.
        def initialize(class_name:, stream:, expression:, args: [], timezone: nil, name: nil, file: false)
          @class_name = class_name.to_s
          @stream     = stream.to_s
          @expression = self.class.normalize_expression(expression)
          @args       = Array(args)
          @timezone   = timezone
          @name       = name&.to_s
          @file       = file
        end

        # Subject where the schedule message lives in NATS (one per unique schedule).
        # e.g. "cosmo.cron.default.report_job" or "cosmo.cron.default.report_job.monthly"
        #
        # @return [String]
        def schedule_subject
          parts = [SUBJECT_PREFIX, @stream, job_name]
          parts << @name if @name
          parts.join(".")
        end

        # Subject where NATS fires the generated job message. A schedule may only target a
        # subject its own stream covers, so every schedule fires into the scheduled stream and
        # the scheduler forwards the job on to {#dispatch_subject}.
        #
        # @return [String]
        def target_subject
          "jobs.#{::Cosmo::Job::StreamFilter::SCHEDULED}.#{job_name}"
        end

        # Subject the scheduler dispatches the fired job to, on the stream that runs it. It carries no lane: the
        # scheduler picks one for each firing (see {Job::Lane.route}).
        #
        # @return [String]
        def dispatch_subject
          "jobs.#{@stream}.#{job_name}"
        end

        # The +schedule:+ option of nats-pure's JetStream#publish that makes the template a schedule.
        # @-shortcuts (+@daily+, +@every 5m+) travel as the cron expression, which the server understands.
        #
        # @return [Hash{Symbol => String}]
        def schedule
          { cron: @expression, target: target_subject, time_zone: @timezone }.compact
        end

        # Headers stored on the schedule template. NATS copies them onto every message it fires,
        # which is how the scheduler learns where the job belongs.
        #
        # @return [Hash{String => String}]
        def headers
          headers = { "X-Stream" => @stream, "X-Subject" => dispatch_subject }
          headers[FILE_HEADER] = "1" if @file
          headers
        end

        # The class name in snake case, as every subject of the entry spells it.
        #
        # @return [String] the underscored job class name used in subjects
        def job_name
          @job_name ||= Utils::String.underscore(@class_name)
        end

        # The entry's settings and the three subjects it uses, as a Hash.
        #
        # @return [Hash] the entry's attributes and subjects, without nil values
        def as_json
          {
            class: @class_name,
            stream: @stream,
            schedule: @expression,
            timezone: @timezone,
            args: @args,
            name: @name,
            schedule_subject: schedule_subject,
            target_subject: target_subject,
            dispatch_subject: dispatch_subject
          }.compact
        end

        # JSON payload sent as the body of the schedule message, built by Job::Data from the job class's own +retry+
        # and +dead+ options, or the defaults when the class can't be loaded here.
        #
        # @return [String]
        def job_payload
          job_class = Utils::String.safe_constantize(@class_name)
          options = job_class.respond_to?(:default_options) ? job_class.default_options : {}
          ::Cosmo::Job::Data.new(@class_name, @args, options.merge(stream: @stream)).to_json
        end

        # A short readable form for logs and the console.
        #
        # @return [String]
        def to_s
          "#<Cosmo::API::Cron::Entry class=#{@class_name} expression=#{@expression} stream=#{@stream}>"
        end
        alias inspect to_s
      end
    end
  end
end

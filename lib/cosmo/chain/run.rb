# frozen_string_literal: true

module Cosmo
  module Chain
    # A chain being recorded by {Chain#chain}: its links, each a list of jobs, and its callbacks.
    class Run
      attr_reader :key, :description, :links, :callbacks

      # Starts an empty run; +key+ tells it apart from the job's other chains and ends the run's batch id.
      #
      # @param key [String]
      # @param description [String, nil]
      def initialize(key, description)
        @key = key
        @description = description
        @links = []
        @callbacks = []
      end

      # Adds a link, run once the one before it is done:
      #
      #   link(ImportOrdersJob, id)                          # one job
      #   link(ImportOrdersJob.set(stream: :imports), id)    # with job options
      #   link([RenderPdfJob, id], [ExportCsvJob, id])       # jobs running side by side
      #   link(:import, ImportOrdersJob, id)                 # named, instead of after its first job's class
      #
      # @param parts [Array] an optional name, then a job class (or a {Job::Setter}) and its arguments, or several
      #   +[class, *args]+ arrays
      # @return [Run] self
      # @raise [Cosmo::ArgumentError] for a link without jobs or with more than {LINK_LIMIT}, a class that isn't a
      #   {Job}, or an invalid or repeated name
      def link(*parts)
        name = parts.shift.to_s if parts.first.is_a?(Symbol) || parts.first.is_a?(String)
        jobs = parts.first.is_a?(Array) ? parts : [parts]
        raise ArgumentError, "a chain link needs a job" if jobs.empty? || jobs.any?(&:empty?)
        raise ArgumentError, "a chain link holds at most #{LINK_LIMIT} jobs, fan the rest out" if jobs.size > LINK_LIMIT

        recorded = jobs.map { |target, *args| job(target, args) }
        links << { name: name ? named(name) : unique(recorded.first[:class]), jobs: recorded }
        self
      end

      # Adds a callback fired once the chain is done, like {Batch#on}: +status+ counts the links that ran.
      #
      # @param event [Symbol] +:success+ or +:complete+
      # @param klass [Class] responds to +on_success+/+on_complete+ with +(status, options)+
      # @param opts [Hash] passed to the callback as +options+
      # @return [Run] self
      # @raise [Cosmo::ArgumentError] for any other event
      def on(event, klass, **opts)
        raise ArgumentError, "event must be :success or :complete" unless Batch::EVENTS.include?(event)

        callbacks << [event, klass, opts]
        self
      end

      # Creates the run's batch in +parent+, holds it open, and starts the first link. A run that already exists,
      # as when the recording job is retried, keeps what it recorded first.
      #
      # @param parent [String] the recording job's batch id
      # @return [void]
      def start(parent)
        run = Batch.new(bid: key, parent:, description:, chain: links)
        run.hold
        callbacks.each { |event, klass, opts| run.on(event, klass, **opts) }
        Chain.link(run.bid, links.first)
      end

      private

      def job(target, args)
        klass, options = target.is_a?(Job::Setter) ? [target.job_class, target.options] : [target, {}]
        raise ArgumentError, "#{target.inspect} is not a Cosmo::Job class" unless klass.is_a?(Class) && klass < Job

        { class: klass.name, args:, options: }
      end

      def named(name)
        raise ArgumentError, "chain link #{name} must be letters, digits, - or _" unless name.match?(LINK_FORMAT)
        raise ArgumentError, "chain #{key} already has a link #{name}" if taken?(name)

        name
      end

      def unique(class_name)
        base = Utils::String.underscore(class_name.split("::").last).delete_suffix("_job")
        name = base
        name = "#{base}_#{links.size + 1}" if taken?(name)
        name
      end

      def taken?(name) = links.any? { |l| l[:name] == name }
    end
  end
end

# frozen_string_literal: true

module Cosmo
  module Workflow
    # A workflow being recorded by {Workflow#workflow}: its nodes, each a list of jobs and the nodes it runs after, and
    # its callbacks.
    class Run
      attr_reader :key, :description, :nodes, :callbacks

      # Starts an empty run; +key+ tells it apart from the job's other runs and ends the run's batch id.
      #
      # @param key [String]
      # @param description [String, nil]
      def initialize(key, description)
        @key = key
        @description = description
        @nodes = []
        @callbacks = []
      end

      # Adds a node, run once every node it runs after is done:
      #
      #   node(:fetch, FetchJob, id)                                 # starts right away
      #   node(:parse, ParseJob, id, after: :fetch)                  # once fetch is done
      #   node(:images, [ResizeJob, id, :small], [ResizeJob, id, :large], after: :fetch)
      #   node(:publish, PublishJob.set(stream: :web), id, after: %i[parse images])
      #
      # @param name [Symbol, String] names the node's batch, and the node in +after:+
      # @param parts [Array] a job class (or a {Job::Setter}) and its arguments, or several +[class, *args]+ arrays
      # @param after [Symbol, String, Array<Symbol, String>, nil] nodes added before this one that must be done first
      # @return [Run] self
      # @raise [Cosmo::ArgumentError] for a node without jobs or with more than {JOB_LIMIT}, a class that isn't a
      #   {Job}, an invalid or repeated name, a node +after:+ names that wasn't added before, or more than {NODE_LIMIT}
      #   nodes
      def node(name, *parts, after: nil)
        add(named(name.to_s), parts, Array(after).map(&:to_s))
      end

      # Adds a callback fired once the run is done, like {Batch#on}: +status+ counts the nodes that ran.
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

      # Creates the run's batch in +parent+, holds it open, and starts every node that runs after nothing. A run that
      # already exists, as when the recording job is retried, keeps what it recorded first.
      #
      # @param parent [String] the recording job's batch id
      # @return [void]
      def start(parent)
        run = Batch.new(bid: key, parent:, description:, workflow: nodes)
        run.hold
        callbacks.each { |event, klass, opts| run.on(event, klass, **opts) }
        Workflow.advance(run.bid)
      end

      # What a run is called in errors.
      #
      # @return [String]
      def kind = "workflow"

      # What one of its nodes is called in errors.
      #
      # @return [String]
      def part = "node"

      private

      def add(name, parts, after)
        jobs = parts.first.is_a?(Array) ? parts : [parts]
        raise ArgumentError, "a #{kind} #{part} needs a job" if jobs.empty? || jobs.any?(&:empty?)
        raise ArgumentError, "a #{kind} #{part} holds at most #{JOB_LIMIT} jobs, fan the rest out" if jobs.size > JOB_LIMIT
        raise ArgumentError, "#{kind} #{key} holds at most #{NODE_LIMIT} #{part}s" if nodes.size >= NODE_LIMIT

        unknown = after.find { |a| !taken?(a) }
        raise ArgumentError, "#{part} #{name} runs after #{unknown}, which must be added before it" if unknown

        nodes << { name:, after:, jobs: jobs.map { |target, *args| job(target, args) } }
        self
      end

      def job(target, args)
        klass, options = target.is_a?(Job::Setter) ? [target.job_class, target.options] : [target, {}]
        raise ArgumentError, "#{target.inspect} is not a Cosmo::Job class" unless klass.is_a?(Class) && klass < Job

        { class: klass.name, args:, options: }
      end

      def named(name)
        raise ArgumentError, "#{kind} #{part} #{name} must be letters, digits, - or _" unless name.match?(NAME_FORMAT)
        raise ArgumentError, "#{kind} #{key} already has a #{part} #{name}" if taken?(name)

        name
      end

      def taken?(name) = nodes.any? { |n| n[:name] == name }
    end
  end
end

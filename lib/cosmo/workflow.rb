# frozen_string_literal: true

require "cosmo/workflow/run"
require "cosmo/workflow/advance"

module Cosmo
  # Lets a job record workflows: nodes of jobs, each started once every node it runs after is done, including what
  # their jobs fan out with {Job#fan_out}. Nodes that don't wait for each other run side by side.
  #
  #   class PublishArticleJob
  #     include Cosmo::Job
  #     include Cosmo::Workflow
  #
  #     def perform(id)
  #       workflow(key: id, description: "Publish #{id}") do |w|
  #         w.node :fetch,   FetchJob, id
  #         w.node :parse,   ParseJob, id, after: :fetch
  #         w.node :images,  [ResizeJob, id, :small], [ResizeJob, id, :large], after: :fetch
  #         w.node :index,   IndexJob, id, after: :parse
  #         w.node :publish, PublishJob, id, after: %i[index images]
  #       end.on(:complete, ArticlePublished, id:)
  #     end
  #   end
  #
  # +parse+ and +images+ start together once +fetch+ is done, +index+ doesn't wait for +images+, and +publish+ waits
  # for both. A node can only run after nodes added before it, so a workflow never has a cycle.
  #
  # +perform+ runs once and only records. Once it returns, every workflow it recorded starts; if it raises, none does.
  # After that the workflow moves on by itself through batches, and no code of the recording job runs again.
  #
  # == How it runs on batches
  #
  # The recording job's workflows sit in a batch of its own, as with {Job#fan_out}: its own id comes from the jid,
  # nested in the job's batch when it has one, so that batch only finishes once every workflow has. Don't call
  # +fan_out+ in a job that records workflows, as both use that batch. Each workflow is a run, a batch nested in it
  # under the workflow's key, held open (see {Batch#hold}) so it can't finish between two nodes; its meta stores the
  # nodes. A node runs in a batch nested in the run, named after the node, created when the node starts. When a
  # node's batch completes, {Workflow::Advance} starts every node that was only waiting for it.
  #
  # A node with a failed job never starts the nodes that run after it, nor those after them, which count as skipped;
  # nodes that don't depend on it go on. Once nothing is running and nothing more can start, the run is released, and
  # completes with the nodes that ran, firing the callbacks given with {Run#on}.
  #
  # A node's jobs get jids fixed by the node and their place in it, so a node started twice, by a retried recording
  # job or by two nodes finishing together, enqueues none of them twice, and a run already created is left as it is.
  #
  # {Chain} is a workflow where each link runs after the one before it.
  module Workflow
    # A node name or a run key ends up in batch ids and jids.
    NAME_FORMAT = /\A[\w-]+\z/

    # The most jobs a node holds: a node with more work enqueues one job that fans it out.
    JOB_LIMIT = 100

    # The most nodes a run holds.
    NODE_LIMIT = 100

    # The most characters of the arguments a description shows.
    LABEL_LIMIT = 60

    # The states a node ends in, see {.states}.
    FINAL = %i[done failed skipped].freeze

    # Makes the job start its recorded workflows once +perform+ returns, by prepending {Starter}.
    #
    # @param base [Class] the job class
    # @return [void]
    # @raise [ArgumentError] when the class is a {Continuable} job
    def self.included(base)
      raise ArgumentError, "#{base} can't include both Cosmo::Workflow and Cosmo::Continuable" if base < Continuable

      base.prepend(Starter)
    end

    # Describes the job that recorded the runs, for the +fan_out+ batch holding them in the web UI.
    #
    # @param klass [Class] the recording job's class
    # @param args [Array] its arguments
    # @return [String] a description such as +PublishArticleJob(13)+, the arguments cut to {LABEL_LIMIT}
    def self.label(klass, args)
      text = args.map { |a| Utils::Json.dump(a) }.join(", ")
      text = "#{text[0, LABEL_LIMIT - 1]}…" if text.length > LABEL_LIMIT
      "#{klass.name}(#{text})"
    end

    # Gives each node its state, from the state of the nodes that started. A node that didn't start is +:skipped+
    # when a node it runs after failed or was skipped, and +:waiting+ otherwise.
    #
    # @param nodes [Array<Hash>] +name+ and +after+ of each node, in the order the run added them
    # @yieldparam name [String] a node
    # @yieldreturn [Symbol, nil] +:running+, +:done+ or +:failed+ for a node that started, nil for one that didn't
    # @return [Hash{String => Symbol}] the state by node name
    def self.states(nodes)
      nodes.each_with_object({}) do |node, states|
        blocked = node[:after].any? { |a| %i[failed skipped].include?(states[a]) }
        states[node[:name]] = yield(node[:name]) || (blocked ? :skipped : :waiting)
      end
    end

    # Starts every node of a run whose nodes it runs after are all done, then releases the run when every node is
    # done, failed or skipped. Reads each node's batch from the bucket's leader, as a stale read could miss a node
    # that just finished and leave the run waiting forever.
    #
    # @param run [String] the run's batch id
    # @return [void]
    def self.advance(run)
      nodes = Utils::Json.parse(Batch.kv.get("#{run}.meta")&.value)&.dig(:workflow) || []
      states = states(nodes) { |name| started(run, name) }
      ready = ready(nodes, states)
      ready.each { |n| start(run, n) }
      Batch.find(run).release if ready.empty? && states.values.all? { |s| FINAL.include?(s) }
    end

    # The nodes that can start: waiting, with every node they run after done.
    #
    # @param nodes [Array<Hash>] the run's nodes
    # @param states [Hash{String => Symbol}] the state by node name, see {.states}
    # @return [Array<Hash>]
    def self.ready(nodes, states)
      nodes.select { |n| states[n[:name]] == :waiting && n[:after].all? { |a| states[a] == :done } }
    end

    # The state of a node that started, read from its batch.
    #
    # @param run [String] the run's batch id
    # @param name [String] a node
    # @return [Symbol, nil] +:running+, +:done+ or +:failed+, nil when the node didn't start
    def self.started(run, name)
      stats = Utils::Json.parse(Batch.kv.get("#{run}.#{name}.ready")&.value)
      return stats[:failed].to_i.positive? ? :failed : :done if stats

      :running if Batch.kv.get("#{run}.#{name}.meta")
    end

    # Starts a node: creates its batch in the run, with {Advance} as its +:complete+ callback, and enqueues its jobs.
    #
    # @param run [String] the run's batch id
    # @param node [Hash] +name+ and +jobs+, as {Run#node} records them
    # @return [void]
    def self.start(run, node)
      batch = Batch.new(bid: node[:name], parent: run)
      batch.on(:complete, Advance, run:)
      base = batch.bid.tr(".", "-")
      batch.jobs(retriable: true) { node[:jobs].each_with_index { |j, i| enqueue(j, "#{base}-#{i}") } }
    end

    # Enqueues one recorded job of a node with its +set+ options and a fixed jid, so starting the node again doesn't
    # enqueue it twice.
    #
    # @param job [Hash] +class+, +args+ and +options+, as {Run#node} records them
    # @param jid [String]
    # @return [String, nil] the jid
    # @raise [Cosmo::ArgumentError] when the job's class no longer exists
    def self.enqueue(job, jid)
      klass = Utils::String.safe_constantize(job[:class])
      raise ArgumentError, "job class #{job[:class]} of a workflow no longer exists" unless klass

      klass.set(**job[:options].to_h.transform_keys(&:to_sym), jid:).perform_async(*job[:args])
    end

    # Wraps the job's +perform+ to start the runs it recorded once it returns.
    module Starter
      # Runs the job, then starts the workflows and chains it recorded. A job that raises starts none.
      #
      # @param args [Array] the job's arguments
      # @return [Object] what the job's +perform+ returns
      def perform(*args)
        @workflow_runs = []
        result = super
        start_runs(args)
        result
      end
    end

    # Records a workflow, started once +perform+ returns. Add nodes in the block or on the returned run:
    #
    #   workflow(key: id) do |w|
    #     w.node :fetch, FetchJob, id
    #     w.node :parse, ParseJob, id, after: :fetch
    #   end
    #
    # @param key [String, Integer, nil] tells the job's runs apart, its place among them by default; pass one when the
    #   runs come from data that may change before a retry
    # @param description [String, nil] shown for the run in the web UI
    # @yieldparam run [Run] the run being recorded
    # @return [Run] add nodes with {Run#node} and callbacks with {Run#on}
    # @raise [Cosmo::NotImplementedError] outside a worker, as in +perform_sync+
    # @raise [Cosmo::ArgumentError] for an invalid or repeated key, or an invalid node
    def workflow(key: nil, description: nil)
      record(Run, key, description, "workflows").tap { |r| yield r if block_given? }
    end

    private

    def record(klass, key, description, what)
      raise NotImplementedError, "#{self.class.name} can't run #{what} inline: #{what} need workers" unless jid && @workflow_runs

      key = (key || (@workflow_runs.size + 1)).to_s
      raise ArgumentError, "key #{key} must be letters, digits, - or _" unless key.match?(NAME_FORMAT)
      raise ArgumentError, "#{self.class.name} already runs key #{key}" if @workflow_runs.any? { |r| r.key == key }

      klass.new(key, description).tap { |r| @workflow_runs << r }
    end

    def start_runs(args)
      return if @workflow_runs.empty?

      empty = @workflow_runs.find { |r| r.nodes.empty? }
      raise ArgumentError, "#{empty.kind} #{empty.key} of #{self.class.name} has no #{empty.part}s" if empty

      fan_out(description: Workflow.label(self.class, args)) { @workflow_runs.each { |r| r.start(batch_of_runs) } }
    end

    def batch_of_runs = Batch.current.bid
  end
end

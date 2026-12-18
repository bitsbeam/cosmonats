# frozen_string_literal: true

RSpec.describe Cosmo::Workflow do
  let(:pool)      { Cosmo::Utils::ThreadPool.new(5) }
  let(:processor) { Cosmo::Job::Processor.new(pool, Concurrent::AtomicBoolean.new, {}, quiet: Concurrent::AtomicBoolean.new) }
  let(:results)   { Results.instance }

  before do
    Cosmo::Config.load("spec/support/cosmo.yml")
    ENV["COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT"] = "0.5"
    create_streams(Cosmo::Config.dig(:setup, :jobs))

    stub_const("StepJob", Class.new do
      include Cosmo::Job

      options stream: :default, retry: 0

      def perform(tag, delay = 0.1)
        sleep delay
        Results.instance << { tag: tag }
      end
    end)

    stub_const("DyingStepJob", Class.new do
      include Cosmo::Job

      options stream: :default, retry: 0, dead: true

      def perform(tag) = raise "boom:#{tag}"
    end)

    stub_const("WorkflowDone", Class.new do
      def on_complete(status, options) = Results.instance << { event: :complete, stats: status.except(:bid), **options }
      def on_success(status, options) = Results.instance << { event: :success, stats: status.except(:bid), **options }
    end)
  end

  after do
    processor.stop
    ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
  end

  describe "#workflow" do
    before { processor.run }

    it "starts each node once all the nodes it runs after are done, and runs the others side by side" do
      stub_const("PublishJob", Class.new do
        include Cosmo::Job
        include Cosmo::Workflow

        options stream: :default, retry: 0

        def perform(id)
          workflow do |w|
            w.node :fetch,   StepJob, "fetch-#{id}"
            w.node :parse,   StepJob, "parse-#{id}", after: :fetch
            w.node :images,  StepJob, "images-#{id}", 1.5, after: :fetch
            w.node :index,   StepJob, "index-#{id}", after: :parse
            w.node :publish, StepJob, "publish-#{id}", after: %i[index images]
          end
        end
      end)

      PublishJob.perform_async(1)

      wait_until(timeout: 15) { results.any? { _1[:tag] == "publish-1" } }
      expect(results.map { _1[:tag] }).to eq(%w[fetch-1 parse-1 index-1 images-1 publish-1])
    end

    it "starts a node once when the nodes it runs after finish together" do
      stub_const("PublishJob", Class.new do
        include Cosmo::Job
        include Cosmo::Workflow

        options stream: :default, retry: 0

        def perform(id)
          workflow(key: "run") do |w|
            3.times { |i| w.node :"part-#{i}", StepJob, "part-#{id}-#{i}", 0 }
            w.node :join, StepJob, "join-#{id}", after: %i[part-0 part-1 part-2]
          end.on(:complete, WorkflowDone)
        end
      end)

      jid = PublishJob.perform_async(2)

      wait_until(timeout: 10) { results.any? { _1[:event] == :complete } }
      sleep 0.5
      expect(results.count { _1[:tag] == "join-2" }).to eq(1)
      expect(Cosmo::API::Batch.new("#{jid[0, 16]}.run.join").stats).to include(total: 1, succeeded: 1)
      expect(results.find { _1[:event] == :complete }[:stats]).to include(total: 4, succeeded: 4, failed: 0)
    end

    it "skips the nodes after a failed node, finishes the others, and completes the run without success" do
      stub_const("PublishJob", Class.new do
        include Cosmo::Job
        include Cosmo::Workflow

        options stream: :default, retry: 0

        def perform(id)
          workflow(key: "run") do |w|
            w.node :fetch,  StepJob, "fetch-#{id}"
            w.node :parse,  DyingStepJob, "parse-#{id}", after: :fetch
            w.node :index,  StepJob, "index-#{id}", after: :parse
            w.node :images, StepJob, "images-#{id}", 0.5, after: :fetch
            w.node :audit,  StepJob, "audit-#{id}"
          end.on(:complete, WorkflowDone, id:).on(:success, WorkflowDone)
        end
      end)

      jid = PublishJob.perform_async(3)

      wait_until(timeout: 10) { results.any? { _1[:event] == :complete } }
      sleep 0.5
      expect(results.filter_map { _1[:tag] }).to contain_exactly("fetch-3", "images-3", "audit-3")
      expect(results.find { _1[:event] == :complete }).to include(id: 3, stats: include(total: 4, succeeded: 3, failed: 1))
      expect(results.none? { _1[:event] == :success }).to be(true)
      states = Cosmo::API::Batch.new("#{jid[0, 16]}.run").workflow.to_h { [_1.name, _1.state] }
      expect(states).to eq("fetch" => :done, "parse" => :failed, "index" => :skipped, "images" => :done, "audit" => :done)
    end

    it "runs workflows and chains the job recorded side by side, each under its own key" do
      stub_const("PublishJob", Class.new do
        include Cosmo::Job
        include Cosmo::Workflow
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(id)
          workflow(key: "graph") { |w| w.node :fetch, StepJob, "fetch-#{id}" }
          chain([StepJob, "first-#{id}"], [StepJob, "second-#{id}"], key: "line")
        end
      end)

      jid = PublishJob.perform_async(4)

      wait_until(timeout: 10) { Cosmo::API::Batch.new(jid[0, 16]).ready? }
      expect(results.map { _1[:tag] }).to contain_exactly("fetch-4", "first-4", "second-4")
      expect(Cosmo::API::Batch.new(jid[0, 16]).children.map(&:name)).to contain_exactly("graph", "line")
    end

    it "raises when run inline, as workflows need workers" do
      stub_const("PublishJob", Class.new do
        include Cosmo::Job
        include Cosmo::Workflow

        def perform(id) = workflow { |w| w.node :fetch, StepJob, id }
      end)

      expect { PublishJob.perform_sync(1) }.to raise_error(Cosmo::NotImplementedError, /workflows need workers/)
    end
  end
end

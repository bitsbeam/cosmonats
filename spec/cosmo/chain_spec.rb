# frozen_string_literal: true

RSpec.describe Cosmo::Chain do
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

    stub_const("FanningStepJob", Class.new do
      include Cosmo::Job

      options stream: :default, retry: 0

      def perform(tag, delay) = fan_out { 3.times { |i| StepJob.set(jid: "#{jid}-#{i}").perform_async("#{tag}-#{i}", delay) } }
    end)

    stub_const("DyingStepJob", Class.new do
      include Cosmo::Job

      options stream: :default, retry: 0, dead: true

      def perform(tag) = raise "boom:#{tag}"
    end)

    stub_const("ChainDone", Class.new do
      def on_complete(status, options) = Results.instance << { event: :complete, stats: status.except(:bid), **options }
      def on_success(status, options) = Results.instance << { event: :success, stats: status.except(:bid), **options }
    end)
  end

  after do
    processor.stop
    ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
  end

  describe ".included" do
    it "raises for a class that doesn't include Cosmo::Job first" do
      expect { Class.new { include Cosmo::Chain } }.to raise_error(Cosmo::ArgumentError, /include Cosmo::Job in .* before Cosmo::Chain/)
    end
  end

  describe "#chain" do
    before { processor.run }

    it "starts each link only after everything the previous one fanned out has finished" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(id)
          chain.link(FanningStepJob, "first-#{id}", 1).link(FanningStepJob, "second-#{id}", 0.1).link(StepJob, "third-#{id}")
        end
      end)

      ReportJob.perform_async(7)

      wait_until(timeout: 15) { results.any? { _1[:tag] == "third-7" } }
      tags = results.map { _1[:tag] }
      expect(tags.first(3)).to all(start_with("first-7-"))
      expect(tags[3, 3]).to all(start_with("second-7-"))
      expect(tags.last).to eq("third-7")
    end

    it "runs the jobs of a link side by side and the next link once all of them are done" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(id) = chain [[StepJob, "slow-#{id}", 1], [StepJob, "fast-#{id}"]], [StepJob, "last-#{id}"]
      end)

      ReportJob.perform_async(2)

      wait_until(timeout: 10) { results.any? { _1[:tag] == "last-2" } }
      expect(results.map { _1[:tag] }).to eq(%w[fast-2 slow-2 last-2])
    end

    it "starts every chain the job recorded, each with its own arguments, in a run under the job's batch" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(ids)
          ids.each { |id| chain(key: "acc-#{id}").link(StepJob, "import-#{id}").link(StepJob, "totals-#{id}") }
        end
      end)

      jid = ReportJob.perform_async([1, 2])

      wait_until(timeout: 10) { Cosmo::API::Batch.new(jid[0, 16]).ready? }
      tags = results.map { _1[:tag] }
      expect(tags).to contain_exactly("import-1", "totals-1", "import-2", "totals-2")
      expect(tags.index("totals-1")).to be > tags.index("import-1")
      expect(tags.index("totals-2")).to be > tags.index("import-2")
      expect(Cosmo::API::Batch.new(jid[0, 16]).description).to eq("ReportJob([1,2])")
      expect(Cosmo::API::Batch.new("#{jid[0, 16]}.acc-1").chain.map { [_1.name, _1.state] }).to eq([["step", :done], ["step_2", :done]])
    end

    it "stops after a link whose job is dead-lettered, and completes the run with the links that ran" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(id)
          chain.link(DyingStepJob, "first-#{id}").link(StepJob, "second-#{id}").on(:complete, ChainDone, id:).on(:success, ChainDone)
        end
      end)

      jid = ReportJob.perform_async(3)

      wait_until(timeout: 10) { results.any? { _1[:event] == :complete } }
      sleep 0.5
      expect(results.find { _1[:event] == :complete }).to include(id: 3, stats: include(total: 1, succeeded: 0, failed: 1))
      expect(results.none? { _1[:event] == :success || _1[:tag] }).to be(true)
      expect(Cosmo::API::Batch.new("#{jid[0, 16]}.1").chain.map(&:state)).to eq(%i[failed skipped])
    end

    it "fires the run's success callback once every link succeeded" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(id) = chain([StepJob, "first-#{id}"], [StepJob, "second-#{id}"]).on(:success, ChainDone, id:)
      end)

      ReportJob.perform_async(5)

      wait_until(timeout: 10) { results.any? { _1[:event] == :success } }
      expect(results.find { _1[:event] == :success }).to include(id: 5, stats: include(total: 2, succeeded: 2, failed: 0))
      expect(results.filter_map { _1[:tag] }).to eq(%w[first-5 second-5])
    end

    it "keeps the batch of the job that recorded it open until the chain is done" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 0

        def perform(id) = chain [StepJob, "first-#{id}"], [StepJob, "second-#{id}"]
      end)
      stub_const("OuterCallback", Class.new do
        def on_complete(status, _opts) = Results.instance << { event: :outer, stats: status.except(:bid) }
      end)

      batch = Cosmo::Batch.new
      batch.jobs { ReportJob.perform_async(4) }
      batch.on(:complete, OuterCallback)

      wait_until(timeout: 10) { results.any? { _1[:event] == :outer } }
      expect(results.filter_map { _1[:tag] || _1[:event] }).to eq(["first-4", "second-4", :outer])
      expect(results.last[:stats]).to include(total: 2, succeeded: 2, failed: 0)
    end

    it "starts nothing when perform raises, and the chains its retry records once" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        options stream: :default, retry: 1, retry_in: ->(*) { 0.1 }

        def perform(id)
          chain [StepJob, "first-#{id}"], [StepJob, "second-#{id}"]
          raise "worker died" if attempt == 1
        end
      end)

      ReportJob.perform_async(9)

      wait_until(timeout: 10) { results.any? { _1[:tag] == "second-9" } }
      sleep 0.5
      expect(results.filter_map { _1[:tag] }).to eq(%w[first-9 second-9])
    end

    it "raises when run inline, as chains need workers" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Chain

        def perform(id) = chain [StepJob, id]
      end)

      expect { ReportJob.perform_sync(1) }.to raise_error(Cosmo::NotImplementedError, /chains need workers/)
    end
  end
end

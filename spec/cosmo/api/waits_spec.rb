# frozen_string_literal: true

RSpec.describe Cosmo::API::Waits do
  subject(:waits) { described_class.instance }

  let(:results) { Results.instance }
  let(:worker) { Cosmo::Job::Processor.new(Cosmo::Utils::ThreadPool.new(4), Concurrent::AtomicBoolean.new, {}, quiet: Concurrent::AtomicBoolean.new) }

  before do
    Cosmo::Config.load("spec/support/cosmo.yml")
    Cosmo.configure { |config| config.scheduled.enabled = true }
    ENV["COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT"] = "0.5"
    ENV["COSMO_STREAM_EMPTY_BACKOFF_MAX"] = "0.5"
    create_streams(Cosmo::Config.dig(:setup, :jobs))
    worker.run
    stub_const("ApprovalJob", Class.new do
      include Cosmo::Job
      include Cosmo::Continuable

      options stream: :default, retry: 0

      def perform(order)
        step(:approval) { Results.instance << [order, await(:approved)] }
        step(:ship) { Results.instance << [order, :shipped] }
      end
    end)
  end

  after do
    worker.stop
    ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
    ENV.delete("COSMO_STREAM_EMPTY_BACKOFF_MAX")
  end

  describe "#count" do
    it "counts the jobs that wait, not the ones that resumed" do
      jids = [1, 2, 3].map { ApprovalJob.perform_async(_1) }
      wait_until(timeout: 5) { waits.count == 3 }

      Cosmo::Continuable.signal(jids.first, :approved)
      wait_until(timeout: 5) { results.include?([1, :shipped]) }

      expect(waits.count).to eq(2)
    end
  end

  describe "#page" do
    it "returns a page of waiting jobs sorted by jid, with what each waits for" do
      %w[order-c order-a order-b].each { |j| ApprovalJob.set(jid: j).perform_async(j) }
      wait_until(timeout: 5) { waits.count == 3 }

      page = waits.page(page: 1, limit: 2)

      expect(page.map { _1[:jid] }).to eq(%w[order-a order-b])
      expect(page.first).to include(class: "ApprovalJob", args: ["order-a"], options: include(stream: "default"),
                                    wait: include(step: "approval", signal: "approved", token: 1))
      expect(waits.page(page: 2, limit: 2).map { _1[:jid] }).to eq(%w[order-c])
    end
  end

  describe "#resume" do
    it "publishes a waiting job again, whose await then waits again" do
      jid = ApprovalJob.perform_async(1)
      wait_until(timeout: 5) { waits.find(jid) }

      expect(waits.resume(jid)).to be true
      wait_until(timeout: 5) { waits.find(jid)&.first&.dig(:wait, :token) == 2 }
      expect(results).to be_empty
    end

    it "returns false for a job that doesn't wait" do
      expect(waits.resume("nobody")).to be false
    end
  end

  describe "#signal!" do
    it "sends the awaited signal without data, resuming the job" do
      jid = ApprovalJob.perform_async(1)
      wait_until(timeout: 5) { waits.find(jid) }

      expect(waits.signal!(jid)).to be true
      wait_until(timeout: 5) { results.include?([1, :shipped]) }
      expect(results).to eq([[1, {}], [1, :shipped]])
    end
  end

  describe "#cancel" do
    it "drops a waiting job with its signals, counting it as failed in its batch" do
      stub_const("CompleteCallback", Class.new do
        def on_complete(status, _opts) = Results.instance << status.except(:bid)
      end)
      batch = Cosmo::Batch.new
      jid = nil
      batch.jobs { jid = ApprovalJob.perform_async(1) }
      batch.on(:complete, CompleteCallback)
      wait_until(timeout: 5) { waits.find(jid) }
      Cosmo::Continuable.signal(jid, :other)

      expect(waits.cancel(jid)).to be true
      wait_until(timeout: 5) { results.any? }
      expect(results).to match([include(total: 1, failed: 1)])
      expect(waits.find(jid)).to be_nil
      expect(waits.signal_data(jid, "other")).to be_nil
      expect(Cosmo::Continuable.signal(jid, :approved)).to be false
    end

    it "returns false for a job that doesn't wait" do
      expect(waits.cancel("nobody")).to be false
    end
  end
end

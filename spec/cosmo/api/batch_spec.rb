# frozen_string_literal: true

RSpec.describe Cosmo::API::Batch do
  let(:concurrency) { 5 }
  let(:pool)        { Cosmo::Utils::ThreadPool.new(concurrency) }
  let(:running)     { Concurrent::AtomicBoolean.new }
  let(:quiet)       { Concurrent::AtomicBoolean.new }
  let(:processor)   { Cosmo::Job::Processor.new(pool, running, {}, quiet: quiet) }
  let(:results)     { Results.instance }

  before do
    Cosmo::Config.load("spec/support/cosmo.yml")
    ENV["COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT"] = "0.5"
    ENV["COSMO_STREAM_EMPTY_BACKOFF_MAX"] = "0.5"
    create_streams(Cosmo::Config.dig(:setup, :jobs))
    processor.run

    stub_const("StatusWorkerJob", Class.new do
      include Cosmo::Job

      options stream: :default, retry: 0

      def perform(tag) = Results.instance << { tag: tag }
    end)

    stub_const("StatusCallback", Class.new do
      def on_complete(*) = Results.instance << { event: :fired }
    end)
  end

  after do
    processor.stop
    ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
    ENV.delete("COSMO_STREAM_EMPTY_BACKOFF_MAX")
  end

  describe ".page" do
    let!(:bids) { Array.new(5) { Cosmo::Batch.new.tap { |b| b.jobs {} }.bid } }

    it "lists the newest batches first and walks to older and newer ones by cursor" do
      first = described_class.page(limit: 2)
      second = described_class.page(before: first.older, limit: 2)
      third = described_class.page(before: second.older, limit: 2)

      expect([first, second, third].map { |p| p.batches.map(&:bid) }).to eq([bids.last(2).reverse, bids[1, 2].reverse, [bids.first]])
      expect([first.newer, third.older]).to eq([nil, nil])
      expect(described_class.page(after: third.newer, limit: 2).batches.map(&:bid)).to eq(second.batches.map(&:bid))
    end

    it "leaves nested batches out" do
      root = Cosmo::Batch.new(bid: "root")
      Cosmo::Batch.new(bid: "child", parent: root.bid)

      expect(described_class.page(limit: 10).batches.map(&:bid)).to eq(["root", *bids.reverse])
    end

    it "lists the batches nested right in a parent, newest first, by cursor" do
      Cosmo::Batch.new(bid: "root")
      3.times { |i| Cosmo::Batch.new(bid: "child-#{i}", parent: "root") }
      Cosmo::Batch.new(bid: "deep", parent: "root.child-0")

      first = described_class.page(parent: "root", limit: 2)
      second = described_class.page(parent: "root", before: first.older, limit: 2)

      expect(first.batches.map(&:bid)).to eq(%w[root.child-2 root.child-1])
      expect(second.batches.map(&:bid)).to eq(%w[root.child-0])
      expect(second.older).to be_nil
    end
  end

  describe ".path" do
    it "returns every batch a nested id names, outermost first" do
      expect(described_class.path("chain-1.import.abc")).to eq(%w[chain-1 chain-1.import chain-1.import.abc])
    end
  end

  describe ".count" do
    it "counts batches up to the limit" do
      3.times { Cosmo::Batch.new.jobs {} }

      expect(described_class.count(limit: 10)).to eq(3)
      expect(described_class.count(limit: 2)).to eq(2)
    end
  end

  describe "#stats" do
    it "reports live counts while the batch is still open" do
      batch = Cosmo::Batch.new
      stub_const("SlowStatusJob", Class.new do
        include Cosmo::Job

        options stream: :default, retry: 0

        def perform = sleep(2)
      end)

      batch.jobs { SlowStatusJob.perform_async }

      entry = described_class.new(batch.bid)
      expect(entry.stats).to eq(total: 1, pending: 1, succeeded: 0, failed: 0)
      expect(entry.ready?).to be false
    end

    it "leaves the slot of a held batch out of its pending jobs" do
      batch = Cosmo::Batch.new
      batch.hold
      Cosmo::Batch.new(parent: batch.bid)

      expect(described_class.new(batch.bid).stats).to include(total: 1, pending: 1, succeeded: 0, failed: 0)
    end

    it "reports final counts once the batch has finalized" do
      batch = Cosmo::Batch.new
      batch.jobs { StatusWorkerJob.perform_async("a") }

      entry = described_class.new(batch.bid)
      wait_until(timeout: 5) { entry.ready? }

      expect(entry.stats).to include(total: 1, pending: 0, succeeded: 1, failed: 0)
    end

    it "reads a finished batch once per process" do
      batch = Cosmo::Batch.new
      batch.jobs { StatusWorkerJob.perform_async("cached") }
      wait_until(timeout: 5) { described_class.new(batch.bid).ready? }
      first = described_class.new(batch.bid).stats
      allow(Cosmo::Batch.kv).to receive(:get).and_call_original

      expect(described_class.new(batch.bid).stats).to eq(first)
      expect(Cosmo::Batch.kv).not_to have_received(:get)
    end

    it "reads an open batch on every call" do
      batch = Cosmo::Batch.new
      batch.hold
      described_class.new(batch.bid).stats
      allow(Cosmo::Batch.kv).to receive(:get).and_call_original

      described_class.new(batch.bid).stats

      expect(Cosmo::Batch.kv).to have_received(:get).with("#{batch.bid}.ready")
    end
  end

  describe "#meta / #parent_id / #created_at" do
    it "exposes creation metadata" do
      batch = Cosmo::Batch.new
      batch.jobs {}

      entry = described_class.new(batch.bid)
      expect(entry.parent_id).to be_nil
      expect(entry.created_at).to be_within(5).of(Time.now.to_i)
    end

    it "exposes the description given at creation" do
      batch = Cosmo::Batch.new(description: 'Import <a href="https://example.com">#1</a>')
      batch.jobs {}

      expect(described_class.new(batch.bid).description).to eq('Import <a href="https://example.com">#1</a>')
      expect(described_class.new(Cosmo::Batch.new.bid).description).to be_nil
    end

    it "records when the batch finished and how long it took" do
      batch = Cosmo::Batch.new
      batch.jobs { StatusWorkerJob.perform_async("a") }

      entry = described_class.new(batch.bid)
      expect(entry.finished_at).to be_nil
      expect(entry.duration).to be_nil
      wait_until(timeout: 5) { entry.ready? }

      expect(entry.finished_at).to be_within(5).of(Time.now.to_i)
      expect(entry.duration).to be_between(0, 5)
    end

    it "exposes the parent bid for a nested batch" do
      parent = Cosmo::Batch.new
      parent.jobs {}
      child = Cosmo::Batch.new(parent: parent.bid)
      child.jobs {}

      expect(described_class.new(child.bid).parent_id).to eq(parent.bid)
    end
  end

  describe "#parent_id" do
    it "reads the parent from a nested batch's path" do
      expect(described_class.new("import.rows").parent_id).to eq("import")
      expect(described_class.new("import").parent_id).to be_nil
    end
  end

  describe "#name" do
    it "returns the last part of a nested batch's path" do
      expect(described_class.new("chain-1.import.abc").name).to eq("abc")
    end
  end

  describe "#children" do
    it "lists the batches nested in it, oldest first, without their own children" do
      Cosmo::Batch.new(bid: "root")
      Cosmo::Batch.new(bid: "first", parent: "root")
      Cosmo::Batch.new(bid: "second", parent: "root", description: "Second")
      Cosmo::Batch.new(bid: "deep", parent: "root.first")

      children = described_class.new("root").children

      expect(children.map(&:bid)).to eq(%w[root.first root.second])
      expect(children.last.description).to eq("Second")
    end
  end

  describe "#nested_count" do
    it "counts the batches nested in it" do
      Cosmo::Batch.new(bid: "root")
      2.times { |i| Cosmo::Batch.new(bid: "child-#{i}", parent: "root") }

      expect(described_class.new("root").nested_count).to eq(2)
      expect(described_class.new("root.child-0").nested_count).to eq(0)
    end
  end

  describe "#workflow" do
    before do
      stub_const("StatusFailingJob", Class.new do
        include Cosmo::Job

        options stream: :default, retry: 0, dead: true

        def perform = raise "boom"
      end)
    end

    it "returns nil for a batch that isn't a run" do
      expect(described_class.new(Cosmo::Batch.new.bid).workflow).to be_nil
    end

    it "gives each node of an open run its state and the nodes it runs after, in the order the run added them" do
      nodes = [{ name: "import", after: [], jobs: [] }, { name: "totals", after: ["import"], jobs: [] },
               { name: "deliver", after: %w[import totals], jobs: [] }]
      run = Cosmo::Batch.new(bid: "run", workflow: nodes)
      run.hold
      Cosmo::Batch.new(bid: "import", parent: run.bid).jobs { nil }
      Cosmo::Batch.new(bid: "totals", parent: run.bid)

      workflow = described_class.new("run").workflow

      expect(workflow.map { [_1.name, _1.after, _1.state] })
        .to eq([["import", [], :done], ["totals", ["import"], :running], ["deliver", %w[import totals], :waiting]])
      expect(workflow.first.batch.bid).to eq("run.import")
    end

    it "reads a finished run's nodes once per process, those that never started as skipped" do
      run = Cosmo::Batch.new(bid: "run", workflow: [{ name: "import", after: [], jobs: [] }])
      run.hold
      run.release
      wait_until(timeout: 5) { described_class.new("run").ready? }
      described_class.new("run").workflow
      allow(Cosmo::Batch.kv).to receive(:direct_entries).and_call_original

      expect(described_class.new("run").workflow.map(&:state)).to eq(%i[skipped])
      expect(Cosmo::Batch.kv).not_to have_received(:direct_entries)
    end

    it "marks a failed node, the nodes after it as skipped, and leaves a node that doesn't depend on it waiting" do
      nodes = [{ name: "import", after: [], jobs: [] }, { name: "totals", after: ["import"], jobs: [] },
               { name: "deliver", after: ["totals"], jobs: [] }, { name: "audit", after: [], jobs: [] }]
      run = Cosmo::Batch.new(bid: "run", workflow: nodes)
      run.hold
      Cosmo::Batch.new(bid: "import", parent: run.bid).jobs { StatusFailingJob.perform_async }
      wait_until(timeout: 5) { described_class.new("run.import").ready? }

      expect(described_class.new("run").workflow.map(&:state)).to eq(%i[failed skipped skipped waiting])
    end
  end

  describe "#callbacks / #callback / #fired?" do
    it "reflects a registered callback before and after it fires" do
      batch = Cosmo::Batch.new
      batch.jobs { StatusWorkerJob.perform_async("a") }
      batch.on(:complete, StatusCallback, marker: "x")

      entry = described_class.new(batch.bid)
      expect(entry.callback(:complete)).to include(class: "StatusCallback", opts: { marker: "x" })
      expect(entry.callbacks[:success]).to be_nil

      wait_until(timeout: 5) { entry.fired?(:complete) }
    end
  end
end

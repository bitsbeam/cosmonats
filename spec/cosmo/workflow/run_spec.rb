# frozen_string_literal: true

RSpec.describe Cosmo::Workflow::Run do
  subject(:run) { described_class.new("1", nil) }

  before do
    stub_const("FetchJob", Class.new { include Cosmo::Job })
    stub_const("ResizeJob", Class.new { include Cosmo::Job })
  end

  describe "#node" do
    it "records each node with its jobs and the nodes it runs after" do
      run.node(:fetch, FetchJob, 1).node(:images, [ResizeJob, 1, :small], [ResizeJob.set(stream: :images), 1, :large], after: :fetch)

      expect(run.nodes).to eq([{ name: "fetch", after: [], jobs: [{ class: "FetchJob", args: [1], options: {} }] },
                               { name: "images", after: ["fetch"],
                                 jobs: [{ class: "ResizeJob", args: [1, :small], options: {} },
                                        { class: "ResizeJob", args: [1, :large], options: { stream: :images } }] }])
    end

    it "rejects a node after a node not added before it, which keeps a workflow free of cycles" do
      expect { run.node(:parse, FetchJob, 1, after: :fetch) }.to raise_error(Cosmo::ArgumentError, /runs after fetch, which must be added before it/)
    end

    it "rejects a node without jobs, a name taken, and more than NODE_LIMIT nodes" do
      Cosmo::Workflow::NODE_LIMIT.times { |i| run.node(:"n#{i}", FetchJob, i) }

      expect { run.node(:empty) }.to raise_error(Cosmo::ArgumentError, /workflow node needs a job/)
      expect { run.node(:n0, FetchJob, 1) }.to raise_error(Cosmo::ArgumentError, /already has a node n0/)
      expect { run.node(:extra, FetchJob, 1) }.to raise_error(Cosmo::ArgumentError, /at most #{Cosmo::Workflow::NODE_LIMIT} nodes/)
    end
  end
end

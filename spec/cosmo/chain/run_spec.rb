# frozen_string_literal: true

RSpec.describe Cosmo::Chain::Run do
  subject(:run) { described_class.new("1", nil) }

  before do
    stub_const("ImportOrdersJob", Class.new { include Cosmo::Job })
    stub_const("Reports::RenderPdfJob", Class.new { include Cosmo::Job })
  end

  describe "#link" do
    it "names each link after its first job's class, numbering a name already taken" do
      run.link(ImportOrdersJob, 1).link([Reports::RenderPdfJob, 1], [ImportOrdersJob, 2]).link(ImportOrdersJob, 3)

      expect(run.links.map { _1[:name] }).to eq(%w[import_orders render_pdf import_orders_3])
      expect(run.links[1][:jobs]).to eq([{ class: "Reports::RenderPdfJob", args: [1], options: {} },
                                         { class: "ImportOrdersJob", args: [2], options: {} }])
    end

    it "takes a link's name and keeps the options given with set" do
      run.link(:import, ImportOrdersJob.set(stream: :imports, jid: "ignored"), 1)

      expect(run.links).to eq([{ name: "import", after: [], jobs: [{ class: "ImportOrdersJob", args: [1], options: { stream: :imports } }] }])
    end

    it "rejects a link without jobs, with too many, or with a class that isn't a job" do
      expect { run.link(:empty) }.to raise_error(Cosmo::ArgumentError, /needs a job/)
      expect { run.link(*Array.new(Cosmo::Workflow::JOB_LIMIT + 1) { [ImportOrdersJob, _1] }) }.to raise_error(Cosmo::ArgumentError, /at most/)
      expect { run.link(String, 1) }.to raise_error(Cosmo::ArgumentError, /not a Cosmo::Job/)
    end

    it "rejects a name taken or one that can't go in a batch id" do
      run.link(:import, ImportOrdersJob, 1)

      expect { run.link(:import, ImportOrdersJob, 2) }.to raise_error(Cosmo::ArgumentError, /already has a link import/)
      expect { run.link("im.port", ImportOrdersJob, 2) }.to raise_error(Cosmo::ArgumentError, /letters, digits/)
    end
  end

  describe "#on" do
    it "rejects an event other than success or complete" do
      expect { run.on(:finish, Class) }.to raise_error(Cosmo::ArgumentError, /success or :complete/)
    end
  end
end

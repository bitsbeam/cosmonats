# frozen_string_literal: true

require "active_job"
require "cosmo/active_job"

ActiveJob::Base.logger = Logger.new(IO::NULL)

class TestActiveJob < ActiveJob::Base
  def initialize(queue: "default", args: [])
    super()
    @queue_name = queue
    @arguments  = args
  end
end

class CriticalJob < ActiveJob::Base
  cosmo_options retry: 5, dead: false

  def initialize
    super
    @queue_name = "critical"
    @arguments  = []
  end
end

class InheritedCriticalJob < CriticalJob
end

class OverriddenJob < CriticalJob
  cosmo_options retry: 1
end

class NoRetryJob < ActiveJob::Base
  cosmo_options retry: false

  def initialize
    super
    @queue_name = "default"
    @arguments  = []
  end
end

class RetryInActiveJob < ActiveJob::Base
  cosmo_options retry_in: ->(count, _exception) { count * 5 }

  def initialize
    super
    @queue_name = "default"
    @arguments  = []
  end
end

class ContinuableActiveJob < ActiveJob::Base
  include ActiveJob::Continuable

  self.queue_adapter = Cosmo::ActiveJobAdapter::Adapter.new

  def perform(items)
    step :collect, start: 0 do |step|
      items[step.cursor..].each do |item|
        Results.instance << item
        step.advance!
      end
    end
  end
end

RSpec.describe Cosmo::ActiveJobAdapter do
  describe Cosmo::ActiveJobAdapter::Options do
    it "sets cosmo_options on the class" do
      expect(CriticalJob.get_cosmo_options).to eq(retry: 5, dead: false)
    end

    it "inherits parent cosmo_options" do
      expect(InheritedCriticalJob.get_cosmo_options).to eq(retry: 5, dead: false)
    end

    it "merges overridden options without mutating parent" do
      expect(OverriddenJob.get_cosmo_options).to eq(retry: 1, dead: false)
      expect(CriticalJob.get_cosmo_options).to eq(retry: 5, dead: false)
    end

    it "returns empty hash for a job with no cosmo_options declared" do
      expect(TestActiveJob.get_cosmo_options).to eq({})
    end

    it "raises ArgumentError for unknown keys" do
      expect { TestActiveJob.cosmo_options(foo: :bar) }
        .to raise_error(ArgumentError, /Unknown cosmo_options key\(s\): foo/)
    end
  end

  describe Cosmo::ActiveJobAdapter::Executor do
    subject(:executor) { described_class.new }

    it "includes Cosmo::Job" do
      expect(described_class.ancestors).to include(Cosmo::Job)
    end

    it "has :default stream as default option" do
      expect(described_class.default_options[:stream]).to eq(:default)
    end

    describe "#perform" do
      it "calls ActiveJob::Base.execute with stringified keys" do
        job_data = { job_class: "TestActiveJob", job_id: "abc", queue_name: "default", arguments: [] }
        expect(ActiveJob::Base).to receive(:execute) do |arg|
          expect(arg).to eq(
            "job_class" => "TestActiveJob",
            "job_id" => "abc",
            "queue_name" => "default",
            "arguments" => []
          )
        end
        executor.perform(job_data)
      end
    end

    describe ".retry_in" do
      it "resolves the retry_in proc from the underlying ActiveJob class's cosmo_options" do
        data = { args: [{ job_class: "RetryInActiveJob" }] }

        handler = described_class.retry_in(data)

        expect(handler).to be_a(Proc)
        expect(handler.call(3, nil)).to eq(15)
      end

      it "returns nil when the job class has no retry_in configured" do
        data = { args: [{ job_class: "TestActiveJob" }] }

        expect(described_class.retry_in(data)).to be_nil
      end

      it "falls back gracefully when the job class cannot be constantized" do
        data = { args: [{ job_class: "TotallyUnknownJobXYZ" }] }

        expect(described_class.retry_in(data)).to be_nil
      end
    end
  end

  describe Cosmo::ActiveJobAdapter::Adapter do
    subject(:adapter) { described_class.new }

    let(:job) { TestActiveJob.new }

    before do
      Cosmo::Config.load("spec/support/cosmo.yml")
      create_streams(Cosmo::Config.dig(:setup, :jobs))
    end

    def published(stream)
      message = client.get_message(stream.to_s, seq: 1)
      [Cosmo::Utils::Json.parse(message.data), message.headers]
    end

    describe "#enqueue" do
      it "publishes an Executor job carrying the serialized ActiveJob to the queue's stream" do
        jid = adapter.enqueue(job)

        payload, = published(:default)
        expect(payload).to include(jid: jid, class: "Cosmo::ActiveJobAdapter::Executor")
        expect(payload[:args].first).to include(job_id: job.job_id)
      end

      it "does not join a Cosmo batch that is open around it" do
        Cosmo::Batch.new.jobs { adapter.enqueue(job) }

        payload, = published(:default)
        expect(payload).not_to have_key(:batch_id)
      end

      context "when the job includes Options with cosmo_options" do
        let(:job) { CriticalJob.new }

        it "applies retry and dead from cosmo_options" do
          adapter.enqueue(job)

          payload, = published(:critical)
          expect(payload).to include(retry: 5, dead: false)
        end
      end

      context "when cosmo_options sets retry: false" do
        let(:job) { NoRetryJob.new }

        it "publishes retry: 0 in the payload" do
          adapter.enqueue(job)

          payload, = published(:default)
          expect(payload[:retry]).to eq(0)
        end
      end

      context "when cosmo_options includes stream:" do
        before do
          CriticalJob.cosmo_options stream: :high
        end

        after do
          CriticalJob.instance_variable_set(:@cosmo_options, { retry: 5, dead: false })
        end

        it "uses the stream from cosmo_options instead of queue_name" do
          adapter.enqueue(CriticalJob.new)

          expect(stream_size(:high)).to eq(1)
          expect(stream_size(:critical)).to eq(0)
        end
      end
    end

    describe "#stopping?" do
      it "lets a Rails continuation run every step while the worker runs" do
        ContinuableActiveJob.perform_now([1, 2, 3])

        expect(Results.instance).to eq([1, 2, 3])
        expect(stream_size(:scheduled)).to eq(0)
      end

      it "stops a Rails continuation at its next checkpoint and enqueues it with its progress while the worker stops" do
        allow(Cosmo::Engine).to receive(:stopping?).and_return(true)

        ContinuableActiveJob.perform_now([1, 2, 3])

        payload, = published(:scheduled)
        expect(Results.instance).to eq([1])
        expect(payload[:args].first).to include(continuation: { completed: [], current: ["collect", 1] })
      end
    end

    describe "#enqueue_at" do
      it "publishes a scheduled Cosmo job" do
        timestamp = Time.now.to_i + 60

        adapter.enqueue_at(job, timestamp)

        _, headers = published(:scheduled)
        expect(headers).to include("Nats-Schedule" => "@at #{Time.at(timestamp).utc.iso8601}", "X-Stream" => "default")
      end
    end
  end
end

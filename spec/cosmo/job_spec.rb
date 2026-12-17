# frozen_string_literal: true

class MyJob
  include Cosmo::Job
end

class Child < MyJob
end

class CustomChild < MyJob
  options stream: :custom
end

class CustomCustomChild < CustomChild
  include Cosmo::Job
end

RSpec.describe Cosmo::Job do
  it "#options" do
    expect(MyJob.default_options).to eq({ dead: true, retry: 3, stream: :default, limit: nil })
    expect(Child.default_options).to eq({ dead: true, retry: 3, stream: :default, limit: nil })
    expect(CustomChild.default_options).to eq({ dead: true, retry: 3, stream: :custom, limit: nil })
    expect(CustomCustomChild.default_options).to eq({ dead: true, retry: 3, stream: :custom, limit: nil })

    CustomChild.default_options[:stream] = :none
    expect(CustomChild.default_options).to eq({ dead: true, retry: 3, stream: :none, limit: nil })
    expect(CustomCustomChild.default_options).to eq({ dead: true, retry: 3, stream: :custom, limit: nil })
  end

  describe "#concurrency_options" do
    it "defaults retry_in to half of duration when not specified" do
      stub_const("ConcurrentJob", Class.new(MyJob) { options limit: { duration: 30, concurrency: 2 } })

      expect(ConcurrentJob.concurrency_options).to include(duration: 30, retry_in: 15)
    end

    it "uses the explicit retry_in when given" do
      stub_const("ConcurrentJob", Class.new(MyJob) { options limit: { duration: 30, concurrency: 2, retry_in: 5 } })

      expect(ConcurrentJob.concurrency_options).to include(duration: 30, retry_in: 5)
    end

    it "takes durations such as 82m for duration and retry_in" do
      stub_const("ConcurrentJob", Class.new(MyJob) { options limit: { duration: "82m", concurrency: 2, retry_in: "30s" } })

      expect(ConcurrentJob.concurrency_options).to include(duration: 4920, retry_in: 30)
      expect(ConcurrentJob.default_options[:limit]).to include(duration: 4920, retry_in: 30)
    end

    it "rejects an invalid duration when the class is defined" do
      expect { Class.new(MyJob) { options limit: { duration: "82 minutes" } } }
        .to raise_error(Cosmo::ArgumentError, /invalid duration: 82 minutes/)
    end
  end

  describe "#retry_in" do
    it "returns nil when retry_in is not configured" do
      expect(MyJob.retry_in).to be_nil
    end

    it "returns the configured proc" do
      handler = ->(count, _exception) { count * 10 }
      stub_const("RetryInJob", Class.new(MyJob) { options retry_in: ->(count, _exception) { count * 10 } })

      expect(RetryInJob.retry_in).to be_a(Proc)
      expect(RetryInJob.retry_in.call(3, nil)).to eq(handler.call(3, nil))
    end

    it "is inherited through default_options like other options" do
      stub_const("RetryInParent", Class.new(MyJob) { options retry_in: ->(count, _exception) { count } })
      stub_const("RetryInChild", Class.new(RetryInParent))

      expect(RetryInChild.retry_in).to be(RetryInParent.default_options[:retry_in])
    end

    it "raises ArgumentError when retry_in is not callable" do
      expect do
        Class.new(MyJob) { options retry_in: 5 }
      end.to raise_error(Cosmo::ArgumentError, /retry_in must be callable/)
    end
  end

  describe "#set" do
    before do
      Cosmo::Config.load("spec/support/cosmo.yml")
      create_streams(Cosmo::Config.dig(:setup, :jobs))
    end

    def payload(stream, seq = 1)
      message = client.get_message(stream, seq: seq)
      [message, Cosmo::Utils::Json.parse(message.data)]
    end

    it "enqueues on the given stream with the given options, keeping a trailing hash argument" do
      jid = MyJob.set(stream: :critical, retry: 0, dead: false).perform_async(1, { url: "https://example.com" })

      message, data = payload("critical")
      expect(message.subject).to eq("jobs.critical.my_job")
      expect(data).to include(jid: jid, args: [1, { url: "https://example.com" }], retry: 0, dead: false)
    end

    it "fixes the jid of one job, so enqueueing it again is a no-op" do
      jids = Array.new(2) { MyJob.set(jid: "report-42").perform_async(1) }

      expect(jids).to eq(%w[report-42 report-42])
      expect(stream_size("default")).to eq(1)
    end

    it "fixes the jids of a bulk from a list or a callable" do
      listed = MyJob.set(jids: %w[a b]).perform_bulk([[1], [2]])
      derived = MyJob.set(jids: ->(args) { "row-#{args.first}" }).perform_bulk([[3], [4]])

      expect([listed, derived]).to eq([%w[a b], %w[row-3 row-4]])
      expect(payload("default", 3)[1]).to include(jid: "row-3")
    end

    it "keeps jid for one job and jids for a bulk" do
      expect { MyJob.set(jid: "a", jids: %w[a]) }.to raise_error(Cosmo::ArgumentError, /not both/)
      expect { MyJob.set(jid: "a").perform_bulk([[1]]) }.to raise_error(Cosmo::ArgumentError, /jid: is for one job/)
      expect { MyJob.set(jids: %w[a]).perform_async(1) }.to raise_error(Cosmo::ArgumentError, /jids: is for perform_bulk/)
      expect { MyJob.set(jids: %w[a]).perform_in(60, 1) }.to raise_error(Cosmo::ArgumentError, /jids: is for perform_bulk/)
      expect(stream_size("default")).to eq(0)
    end

    it "rejects jids that are not one per job" do
      expect { MyJob.set(jids: %w[a]).perform_bulk([[1], [2]]) }.to raise_error(Cosmo::ArgumentError, /expected 2 jids, got 1/)
      expect { MyJob.set(jids: ["a b"]).perform_bulk([[1]]) }.to raise_error(Cosmo::ArgumentError, /jid must be/)
      expect(stream_size("default")).to eq(0)
    end

    it "dispatches a delayed job to the given stream" do
      MyJob.set(stream: :critical).perform_in(60, 1)
      MyJob.set(stream: :critical).perform_at(Time.now + 60, 2)

      expect(payload("scheduled", 1).first.headers).to include("X-Stream" => "critical", "X-Subject" => "jobs.critical.my_job")
      expect(payload("scheduled", 2).first.headers).to include("X-Stream" => "critical")
    end

    it "leaves the class options untouched" do
      MyJob.set(stream: :critical).perform_async(1)

      expect(MyJob.default_options[:stream]).to eq(:default)
    end

    it "enqueues in bulk with the given options" do
      MyJob.set(stream: :critical, retry: 0).perform_bulk([[1], [2]])

      expect(payload("critical", 2).last).to include(args: [2], retry: 0)
    end

    it "rejects options the message does not carry" do
      expect { MyJob.set(limit: { duration: 5 }) }.to raise_error(Cosmo::ArgumentError, /unknown job options limit/)
      expect { MyJob.set(queue: :critical) }.to raise_error(Cosmo::ArgumentError, /use stream: instead of queue:/)
    end
  end

  describe "#perform_bulk" do
    before do
      Cosmo::Config.load("spec/support/cosmo.yml")
      create_streams(Cosmo::Config.dig(:setup, :jobs))
    end

    def payloads(stream, count)
      (1..count).map { Cosmo::Utils::Json.parse(client.get_message(stream, seq: _1).data) }
    end

    it "enqueues one job per argument list, in order, across chunks" do
      stub_const("Cosmo::Job::Enqueuer::CHUNK_SIZE", 2)

      jids = MyJob.perform_bulk([[1], [2], [3, { url: "https://example.com" }]])

      expect(payloads("default", 3).map { _1[:args] }).to eq([[1], [2], [3, { url: "https://example.com" }]])
      expect(payloads("default", 3).map { _1[:jid] }).to eq(jids)
    end

    it "delays every job" do
      MyJob.perform_bulk([[1], [2]], in: 60)

      expect(stream_size("scheduled")).to eq(2)
      expect(client.get_message("scheduled", seq: 2).headers).to include("X-Stream" => "default")
    end

    it "purges the delayed jobs of one class with a single subject filter" do
      stub_const("OtherJob", Class.new { include Cosmo::Job })
      MyJob.perform_bulk([[1], [2], [3]], in: 3600)
      OtherJob.perform_bulk([[4]], in: 3600)

      purged = client.purge("scheduled", "cosmo.delayed.my_job.>")

      expect(purged).to eq(3)
      expect(stream_size("scheduled")).to eq(1)
      expect(client.get_message("scheduled", seq: 4).subject).to start_with("cosmo.delayed.other_job.")
    end

    it "counts every job in the current batch" do
      batch = Cosmo::Batch.new
      batch.jobs { MyJob.perform_bulk([[1], [2], [3]]) }

      expect(Cosmo::API::Batch.new(batch.bid).stats).to include(total: 3)
    end

    it "rejects anything but a list of argument arrays" do
      expect { MyJob.perform_bulk([1, 2]) }.to raise_error(Cosmo::ArgumentError, /array of argument arrays/)
      expect(stream_size("default")).to eq(0)
    end
  end

  describe "#fan_out" do
    let(:pool)      { Cosmo::Utils::ThreadPool.new(5) }
    let(:processor) { Cosmo::Job::Processor.new(pool, Concurrent::AtomicBoolean.new, {}, quiet: Concurrent::AtomicBoolean.new) }
    let(:results)   { Results.instance }

    before do
      Cosmo::Config.load("spec/support/cosmo.yml")
      ENV["COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT"] = "0.5"
      create_streams(Cosmo::Config.dig(:setup, :jobs))
      processor.run

      stub_const("ChunkJob", Class.new do
        include Cosmo::Job

        options stream: :default, retry: 0

        def perform(tag)
          sleep 0.3
          Results.instance << { tag: tag }
        end
      end)

      stub_const("FanOutCallback", Class.new do
        def on_complete(status, _opts) = Results.instance << { event: :complete, bid: status[:bid], stats: status.except(:bid) }
      end)
    end

    after do
      processor.stop
      ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
    end

    it "keeps the job's batch open until the jobs it fans out finish" do
      stub_const("FanningJob", Class.new do
        include Cosmo::Job

        options stream: :default, retry: 0

        def perform = fan_out { %w[a b c].each { |t| ChunkJob.perform_async(t) } }
      end)

      batch = Cosmo::Batch.new
      batch.jobs { FanningJob.perform_async }
      batch.on(:complete, FanOutCallback)

      wait_until(timeout: 10) { results.any? { _1[:event] == :complete } }
      expect(results.filter_map { _1[:tag] }).to contain_exactly("a", "b", "c")
      expect(results.last[:event]).to eq(:complete)
      expect(results.last[:stats]).to include(total: 2, succeeded: 2, failed: 0)
    end

    it "reopens the same batch when the job is retried" do
      stub_const("RetriedFanningJob", Class.new do
        include Cosmo::Job

        options stream: :default, retry: 1, retry_in: ->(*) { 0.1 }

        def perform
          fan_out { ChunkJob.set(jid: "#{jid}-chunk").perform_async("chunk") }
          raise "worker died" if attempt == 1
        end
      end)

      batch = Cosmo::Batch.new
      batch.jobs { RetriedFanningJob.perform_async }
      batch.on(:complete, FanOutCallback)

      wait_until(timeout: 10) { results.any? { _1[:event] == :complete } }
      expect(results.last[:stats]).to include(total: 2, succeeded: 2, failed: 0)
      expect(results.count { _1[:tag] == "chunk" }).to eq(1)
    end

    it "names its batch after the first 16 characters of a generated jid" do
      job = ChunkJob.new
      job.jid = "0123456789abcdef01234567"

      expect(job.fan_out { nil }.bid).to eq("0123456789abcdef")
    end

    it "returns a batch of its own, named after the whole jid, when the job is in no batch and has its own jid" do
      job = ChunkJob.new
      job.jid = "lonely"

      batch = job.fan_out { ChunkJob.perform_async("x") }

      expect(batch.bid).to eq("lonely")
      expect(batch.parent_id).to be_nil
      expect(Cosmo::API::Batch.new(batch.bid).description).to eq("ChunkJob")
      expect(Cosmo::API::Batch.new(batch.bid).stats).to include(total: 1)
    end
  end
end

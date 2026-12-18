# frozen_string_literal: true

RSpec.describe Cosmo::Continuable do
  let(:results) { Results.instance }

  after do
    @worker&.stop
    ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
    ENV.delete("COSMO_STREAM_EMPTY_BACKOFF_MAX")
  end

  def start_worker
    Cosmo::Config.load("spec/support/cosmo.yml")
    Cosmo.configure { |config| config.scheduled.enabled = true }
    ENV["COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT"] = "0.5"
    ENV["COSMO_STREAM_EMPTY_BACKOFF_MAX"] = "0.5"
    create_streams(Cosmo::Config.dig(:setup, :jobs))
    @worker = Cosmo::Job::Processor.new(Cosmo::Utils::ThreadPool.new(4), Concurrent::AtomicBoolean.new, {}, quiet: Concurrent::AtomicBoolean.new)
    @worker.run
  end

  def waiting?(jid)
    !Cosmo::API::Waits.instance.find(jid).nil?
  end

  describe ".included" do
    it "raises for a job class that records chains" do
      klass = Class.new do
        include Cosmo::Job
        include Cosmo::Chain
      end

      expect { klass.include(described_class) }.to raise_error(Cosmo::ArgumentError, /both Cosmo::Workflow and Cosmo::Continuable/)
    end
  end

  describe "#step" do
    it "runs every step in order, calling a step's method when it has no block" do
      stub_const("ReportJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        def perform(month)
          step(:collect) { Results.instance << "collect #{month}" }
          step :render
          step :deliver
        end

        def render = Results.instance << "render"

        def deliver(step) = Results.instance << "deliver #{step.name}"
      end)

      ReportJob.perform_sync(5)

      expect(results).to eq(["collect 5", "render", "deliver deliver"])
    end

    context "when the job runs on a worker" do
      let(:pool) { Cosmo::Utils::ThreadPool.new(2) }
      let(:running) { Concurrent::AtomicBoolean.new }
      let(:quiet) { Concurrent::AtomicBoolean.new }
      let(:processor) { Cosmo::Job::Processor.new(pool, running, {}, quiet:) }

      before do
        Cosmo::Config.load("spec/support/cosmo.yml")
        Cosmo.configure { |config| config.scheduled.enabled = true }
        ENV["COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT"] = "0.5"
        ENV["COSMO_STREAM_EMPTY_BACKOFF_MAX"] = "0.5"
        ENV["COSMO_QUIET_IDLE_SLEEP"] = "0.1"
        stub_const("Cosmo::Continuable::RESUME_DELAY", 1)
        create_streams(Cosmo::Config.dig(:setup, :jobs))
        processor.run

        gate = quiet
        stub_const("ImportJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 0

          define_method(:perform) do |items|
            step(:prepare) { Results.instance << "prepare" }

            step :import, start: 0 do |step|
              Results.instance << :resumed if step.resumed?
              items[step.cursor..].each do |item|
                Results.instance << item
                gate.make_true if item == 2 && !step.resumed?
                step.advance!
              end
            end

            step(:finish) { Results.instance << jid }
          end
        end)
      end

      after do
        processor.stop
        ENV.delete("COSMO_JOBS_SCHEDULER_FETCH_TIMEOUT")
        ENV.delete("COSMO_STREAM_EMPTY_BACKOFF_MAX")
        ENV.delete("COSMO_QUIET_IDLE_SLEEP")
      end

      it "stops at a checkpoint while the worker is quiet, then resumes as the same job where it stopped" do
        jid = ImportJob.perform_async([1, 2, 3])
        wait_until(timeout: 5) { results.include?(2) && processor.busy.zero? }

        quiet.make_false
        wait_until(timeout: 5) { results.include?(jid) }

        expect(results - [:resumed]).to eq(["prepare", 1, 2, 3, jid])
        expect(results.index(:resumed)).to eq(3)
      end

      it "resumes a step that failed after moving its cursor, without using up its retries" do
        failed = Concurrent::AtomicBoolean.new
        stub_const("FlakyImportJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 0

          define_method(:perform) do |items|
            step :import, start: 0 do |step|
              items[step.cursor..].each do |item|
                raise "connection lost" if item == 3 && failed.make_true

                Results.instance << item
                step.advance!
              end
            end
          end
        end)

        FlakyImportJob.perform_async([1, 2, 3, 4])
        wait_until(timeout: 10) { results.include?(4) }

        expect(results).to eq([1, 2, 3, 4])
        expect(stream_size("dead")).to eq(0)
      end

      it "counts the failures before a resumption toward its retries" do
        runs = Concurrent::AtomicFixnum.new
        stub_const("FailingImportJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 1, retry_in: ->(*) { 1 }

          define_method(:perform) do
            run = runs.increment
            raise "boom #{run}" unless run == 2

            step :import, start: 0 do |step|
              step.advance!
              raise "boom 2"
            end
          end
        end)

        FailingImportJob.perform_async
        wait_until(timeout: 10) { stream_size("dead") == 1 }

        expect(runs.value).to eq(3)
      end

      it "reports the job's attempt to the error handlers, counting the failures before a resumption" do
        runs = Concurrent::AtomicFixnum.new
        stub_const("FailingImportJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 1, retry_in: ->(*) { 1 }

          define_method(:perform) do
            run = runs.increment
            raise "boom #{run}" unless run == 2

            step :import, start: 0 do |step|
              step.advance!
              raise "boom 2"
            end
          end
        end)
        Cosmo.configure { |config| config.error_handlers << ->(error, context) { Results.instance << [error.message, context[:attempt]] } }

        FailingImportJob.perform_async
        wait_until(timeout: 10) { stream_size("dead") == 1 }

        expect(results).to eq([["boom 1", 1], ["boom 2", 2], ["boom 3", 2]])
      end

      it "gives up on a job resumed more often than its resumptions allow, keeping its progress but not its counts" do
        stub_const("BrokenImportJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 0, resumptions: 1

          def perform
            step :import, start: 0 do |step|
              step.advance!
              raise "bad row #{step.cursor}"
            end
          end
        end)

        BrokenImportJob.perform_async
        wait_until(timeout: 10) { stream_size("dead") == 1 }

        job = Cosmo::API::Stream.new("dead").messages.first
        expect(job.error_class).to eq("Cosmo::ResumeLimitError")
        expect(Cosmo::Utils::Json.parse(job.message.data)[:continuation]).to eq(completed: [], current: ["import", 2])
      end

      it "keeps a resumed job in its batch, which finishes once the job does" do
        failed = Concurrent::AtomicBoolean.new
        stub_const("FlakyImportJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 0

          define_method(:perform) do |items|
            step :import, start: 0 do |step|
              items[step.cursor..].each do |item|
                raise "connection lost" if item == 2 && failed.make_true

                Results.instance << item
                step.advance!
              end
            end
          end
        end)
        stub_const("SuccessCallback", Class.new do
          def on_success(status, _opts) = Results.instance << { event: :success, stats: status.except(:bid) }
        end)
        batch = Cosmo::Batch.new
        batch.jobs { FlakyImportJob.perform_async([1, 2, 3]) }
        batch.on(:success, SuccessCallback)
        wait_until(timeout: 5) { failed.true? && processor.busy.zero? }
        finished_early = results.any?(Hash)

        wait_until(timeout: 10) { results.any?(Hash) }

        expect(finished_early).to be false
        expect(results).to match([1, 2, 3, { event: :success, stats: include(total: 1, succeeded: 1, failed: 0) }])
      end
    end
  end

  describe "#step with a wait" do
    context "when the job runs on a worker" do
      before { start_worker }

      it "waits before a step given in:, holding no worker thread, then runs it" do
        stub_const("ReminderJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 0

          def perform
            step(:send) { Results.instance << :sent }
            step(:remind, in: 1) { Results.instance << :reminded }
          end
        end)

        jid = ReminderJob.perform_async
        wait_until(timeout: 5) { waiting?(jid) && @worker.busy.zero? }
        waited = results.dup

        wait_until(timeout: 10) { results.include?(:reminded) }

        expect(waited).to eq([:sent])
        expect(results).to eq(%i[sent reminded])
        expect(waiting?(jid)).to be false
      end
    end

    context "when the job runs inline" do
      it "raises once a step waits" do
        stub_const("ReminderJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          def perform
            step(:remind, in: 1) { Results.instance << :reminded }
          end
        end)

        expect { ReminderJob.perform_sync }.to raise_error(Cosmo::NotImplementedError, /can't wait inline/)
        expect(results).to be_empty
      end
    end
  end

  describe "#await" do
    context "when the job runs on a worker" do
      before do
        start_worker
        stub_const("ApprovalJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          options stream: :default, retry: 0

          def perform(timeout)
            step(:request) { Results.instance << :requested }
            step :approval do
              Results.instance << :awaiting
              Results.instance << await(:approved, timeout:)
            end
            step(:finish) { Results.instance << :finished }
          end
        end)
      end

      it "resumes the step with the signal's data once the signal is sent, running the step again from its start" do
        jid = ApprovalJob.perform_async(nil)
        wait_until(timeout: 5) { waiting?(jid) }

        described_class.signal(jid, :approved, by: "ann")
        wait_until(timeout: 5) { results.include?(:finished) }

        expect(results).to eq([:requested, :awaiting, :awaiting, { by: "ann" }, :finished])
        wait_until(timeout: 5) { Cosmo::API::Waits.instance.signal_data(jid, "approved").nil? }
      end

      it "deletes the timeout's timer once the signal resumes the job" do
        jid = ApprovalJob.perform_async(60)
        wait_until(timeout: 5) { waiting?(jid) }
        timers = stream_size("scheduled")

        described_class.signal(jid, :approved)
        wait_until(timeout: 5) { results.include?(:finished) }

        expect(timers).to eq(1)
        expect(stream_size("scheduled")).to eq(0)
      end

      it "returns a signal sent before the job reaches it, without waiting" do
        jid = SecureRandom.hex(12)
        described_class.signal(jid, :approved, by: "bob")

        ApprovalJob.set(jid:).perform_async(nil)
        wait_until(timeout: 5) { results.include?(:finished) }

        expect(results).to eq([:requested, :awaiting, { by: "bob" }, :finished])
      end

      it "returns :timeout when the signal doesn't arrive in time" do
        ApprovalJob.perform_async(1)
        wait_until(timeout: 10) { results.include?(:finished) }

        expect(results).to eq(%i[requested awaiting awaiting timeout finished])
      end

      it "returns :timeout once config.waits.max_wait passes when no timeout is given" do
        Cosmo.configure { |c| c.waits.max_wait = 1 }

        ApprovalJob.perform_async(nil)
        wait_until(timeout: 10) { results.include?(:finished) }

        expect(results).to eq(%i[requested awaiting awaiting timeout finished])
      end
    end

    context "when the job runs inline" do
      it "raises" do
        stub_const("ApprovalJob", Class.new do
          include Cosmo::Job
          include Cosmo::Continuable

          def perform
            step(:approval) { await(:approved) }
          end
        end)

        expect { ApprovalJob.perform_sync }.to raise_error(Cosmo::NotImplementedError, /can't wait inline/)
      end
    end

    it "raises outside a step" do
      stub_const("ApprovalJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        def perform = await(:approved)
      end)

      expect { ApprovalJob.perform_sync }.to raise_error(Cosmo::InvalidStepError, /inside a step/)
    end
  end

  describe ".signal" do
    before { start_worker }

    it "drops a signal no job reads once config.waits.signal_ttl passes" do
      Cosmo.configure { |c| c.waits.signal_ttl = 1 }
      jid = SecureRandom.hex(12)

      described_class.signal(jid, :approved, by: "ann")
      stored = Cosmo::API::Waits.instance.signal_data(jid, "approved")
      wait_until(timeout: 5) { Cosmo::API::Waits.instance.signal_data(jid, "approved").nil? }

      expect(stored).to eq(by: "ann")
      expect(Cosmo::API::Waits.instance.signal_data(jid, "approved")).to be_nil
    end

    it "returns true when it resumes a job waiting for the signal" do
      stub_const("ApprovalJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        options stream: :default, retry: 0

        def perform
          step(:approval) { Results.instance << await(:approved) }
        end
      end)
      jid = ApprovalJob.perform_async
      wait_until(timeout: 5) { waiting?(jid) }

      expect(described_class.signal(jid, :approved)).to be true
      wait_until(timeout: 5) { results.any? }
      expect(results).to eq([{}])
    end

    it "returns false and keeps the signal when no job waits for it" do
      expect(described_class.signal("nobody", :approved, ok: true)).to be false
      expect(Cosmo::API::Waits.instance.signal_data("nobody", "approved")).to eq(ok: true)
    end

    it "raises for a name that isn't one subject token" do
      expect { described_class.signal("nobody", "a.b") }.to raise_error(Cosmo::ArgumentError, /signal name/)
    end
  end

  describe "#ctx" do
    before { start_worker }

    it "keeps values between steps while the job waits" do
      stub_const("ChargeJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        options stream: :default, retry: 0

        def perform
          step(:charge) { ctx[:charge] = { id: "ch_1", amounts: [1, 2] } }
          step(:receipt, in: 1) { Results.instance << ctx[:charge] }
        end
      end)

      ChargeJob.perform_async
      wait_until(timeout: 10) { results.any? }

      expect(results).to eq([{ id: "ch_1", amounts: [1, 2] }])
    end
  end

  describe "#halt!" do
    it "ends the job, skipping the steps after it" do
      stub_const("OrderJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        def perform
          step :check do
            Results.instance << :checked
            halt!
            Results.instance << :after_halt
          end
          step(:ship) { Results.instance << :shipped }
        end
      end)

      OrderJob.perform_sync

      expect(results).to eq([:checked])
    end
  end

  describe "#fan_out" do
    before { start_worker }

    it "waits for the jobs a step fans out before running the next step" do
      stub_const("ReserveJob", Class.new do
        include Cosmo::Job

        options stream: :default, retry: 0

        def perform(item)
          sleep 0.3
          Results.instance << item
        end
      end)
      stub_const("FulfillJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        options stream: :default, retry: 0

        def perform(items)
          step :reserve do
            fan_out { items.each { |i| ReserveJob.set(jid: "#{jid}-#{i}").perform_async(i) } }
          end
          step(:ship) { Results.instance << :shipped }
        end
      end)

      jid = FulfillJob.perform_async([1, 2, 3])
      wait_until(timeout: 10) { results.include?(:shipped) }

      expect(results.last).to eq(:shipped)
      expect(results.first(3)).to contain_exactly(1, 2, 3)
      expect(Cosmo::API::Batch.new("#{jid[0, 16]}-reserve").stats).to include(total: 3, failed: 0)
    end

    it "raises when a step fans out twice" do
      stub_const("FulfillJob", Class.new do
        include Cosmo::Job
        include Cosmo::Continuable

        options stream: :default, retry: 0

        def perform
          step :reserve do
            fan_out { nil }
            fan_out { nil }
          rescue Cosmo::InvalidStepError => e
            Results.instance << e.message
          end
        end
      end)

      FulfillJob.perform_async
      wait_until(timeout: 5) { results.any? }

      expect(results).to eq(["step reserve fans out twice"])
    end
  end
end

# frozen_string_literal: true

RSpec.describe Cosmo::Continuable do
  let(:results) { Results.instance }

  describe ".included" do
    it "raises for a job class that records chains" do
      klass = Class.new do
        include Cosmo::Job
        include Cosmo::Chain
      end

      expect { klass.include(described_class) }.to raise_error(Cosmo::ArgumentError, /both Cosmo::Chain and Cosmo::Continuable/)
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
end

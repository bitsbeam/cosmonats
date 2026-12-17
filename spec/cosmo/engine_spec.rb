# frozen_string_literal: true

RSpec.describe Cosmo::Engine do
  let(:pool) { instance_double(Cosmo::Utils::ThreadPool) }
  let(:running) { Concurrent::AtomicBoolean.new }
  let(:heartbeat) { instance_double(Cosmo::Heartbeat, beat: nil).tap { allow(_1).to receive(:start).and_return(_1) } }

  before do
    allow(Cosmo::Config).to receive(:fetch).with(:concurrency, 1).and_return(2)
    allow(Cosmo::Config).to receive(:[]).with(:timeout).and_return(10)
    allow(Cosmo::Utils::ThreadPool).to receive(:new).and_return(pool)
    allow(pool).to receive(:shutdown)
    allow(pool).to receive(:wait_for_termination).and_return(true)
    allow(Cosmo::Heartbeat).to receive(:new).and_return(heartbeat)
  end

  describe ".instance" do
    it "returns singleton instance" do
      expect(described_class.instance).to be(described_class.instance)
    end
  end

  describe ".run" do
    it "delegates to instance" do
      allow_any_instance_of(described_class).to receive(:run)
      described_class.run("jobs")
    end
  end

  describe ".processors_for" do
    it "returns the processor the type names" do
      expect(described_class.processors_for("jobs")).to eq([Cosmo::Job::Processor])
    end

    it "returns every processor when the type names none" do
      expect(described_class.processors_for(nil)).to eq([Cosmo::Job::Processor, Cosmo::Stream::Processor])
      expect(described_class.processors_for("actions")).to eq([Cosmo::Job::Processor, Cosmo::Stream::Processor])
    end
  end

  describe "#initialize" do
    it "initializes with concurrency from config" do
      expect(Cosmo::Config).to receive(:fetch).with(:concurrency, 1)
      expect(Cosmo::Utils::ThreadPool).to receive(:new).with(2)
      described_class.new
    end
  end

  describe "#run" do
    let(:engine) { described_class.new }
    let(:signal_handler) { instance_double(Cosmo::Utils::Signal) }
    let(:job_processor) { instance_double(Cosmo::Job::Processor) }
    let(:stream_processor) { instance_double(Cosmo::Stream::Processor) }

    before do
      allow(Cosmo::Utils::Signal).to receive(:trap).and_return(signal_handler)
      allow(signal_handler).to receive(:wait).and_return("INT")
      allow(Cosmo::Job::Processor).to receive(:run).and_return(job_processor)
      allow(Cosmo::Stream::Processor).to receive(:run).and_return(stream_processor)
      allow(engine).to receive(:shutdown)
    end

    it "traps signals" do
      expect(Cosmo::Utils::Signal).to receive(:trap).with(:INT, :TERM, :TSTP, :CONT, :USR1, :TTIN)
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
    end

    it "runs specific processor type" do
      expect(Cosmo::Job::Processor).to receive(:run).with(pool, anything, {}, quiet: anything)
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
    end

    it "runs all processors when type is nil" do
      expect(Cosmo::Job::Processor).to receive(:run).with(pool, anything, {}, quiet: anything)
      expect(Cosmo::Stream::Processor).to receive(:run).with(pool, anything, {}, quiet: anything)
      expect { engine.run(nil, {}) }.to output(anything).to_stdout
    end

    it "waits for signal and shuts down" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      expect(signal_handler).to receive(:wait).and_return("INT")
      expect(engine).to receive(:shutdown)
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
    end

    context "when http port is configured" do
      let(:http_server) { instance_double(Cosmo::HTTPServer) }

      before do
        allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
        allow(Cosmo::Config).to receive(:dig).and_call_original
        allow(Cosmo::Config).to receive(:dig).with(:http, :port).and_return(9090)
        allow(Cosmo::Config).to receive(:dig).with(:http, :host).and_return("127.0.0.1")
      end

      it "starts the HTTP server" do
        expect(Cosmo::HTTPServer).to receive(:new).with(host: "127.0.0.1", port: 9090).and_return(http_server)
        expect(http_server).to receive(:start).and_return(http_server)
        expect { engine.run("jobs", {}) }.to output(anything).to_stdout
      end
    end

    it "starts the heartbeat with the command options" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      expect(Cosmo::Heartbeat).to receive(:new).with(engine, options: { streams: ["default"] }).and_return(heartbeat)
      expect(heartbeat).to receive(:start).and_return(heartbeat)
      expect { engine.run("jobs", { streams: ["default"] }) }.to output(anything).to_stdout
    end

    it "does not start the heartbeat when no processors are running" do
      expect(Cosmo::Heartbeat).not_to receive(:new)
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
    end

    it "beats right away when quiet mode changes" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      allow(signal_handler).to receive(:wait).and_return("TSTP", "CONT", "TERM")
      expect(heartbeat).to receive(:beat).twice
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
    end

    it "does not start the HTTP server without a port" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      expect(Cosmo::HTTPServer).not_to receive(:new)
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
    end

    it "enters quiet mode on TSTP without shutting down, then shuts down on a later INT/TERM" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      allow(signal_handler).to receive(:wait).and_return("TSTP", "INT")
      expect(engine).to receive(:shutdown).once
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
      expect(engine.instance_variable_get(:@quiet).true?).to be true
    end

    it "lifts quiet mode on CONT and keeps waiting for a shutdown signal" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      allow(signal_handler).to receive(:wait).and_return("TSTP", "CONT", "TERM")
      expect(engine).to receive(:shutdown).once
      expect { engine.run("jobs", {}) }.to output(anything).to_stdout
      expect(engine.instance_variable_get(:@quiet).true?).to be false
    end

    it "drains and self-terminates on USR1, once the pool goes idle" do
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      real_handler = Cosmo::Utils::Signal.new
      allow(Cosmo::Utils::Signal).to receive(:trap).and_return(real_handler)
      allow(pool).to receive(:wait_idle)
      expect(engine).to receive(:shutdown).once

      thread = Thread.new { engine.run("jobs", {}) }
      sleep 0.05
      real_handler.push(:USR1)

      expect(thread.join(1)).to eq(thread)
      expect(engine.instance_variable_get(:@quiet).true?).to be true
      expect(pool).to have_received(:wait_idle)
    end
  end

  describe ".stopping?" do
    it "returns false in a process that never built an engine" do
      described_class.instance_variable_set(:@instance, nil)

      expect(described_class.stopping?).to be false
    end
  end

  describe "#stopping?" do
    let(:engine) { described_class.new }
    let(:handler) { Cosmo::Utils::Signal.new }

    before do
      allow(Cosmo::Utils::Signal).to receive(:trap).and_return(handler)
      allow(Cosmo::Job::Processor).to receive(:run) do |_, running, *|
        running.make_true
        instance_double(Cosmo::Job::Processor)
      end
      allow(heartbeat).to receive(:stop)
    end

    it "returns false before the engine runs" do
      expect(engine.stopping?).to be false
    end

    it "returns true while the engine is quiet, and false again once it resumes" do
      thread = Thread.new { engine.run("jobs", {}) }
      wait_until(timeout: 1) { engine.running? }
      running = engine.stopping?

      handler.push(:TSTP)
      wait_until(timeout: 1) { engine.state == "quiet" }
      quiet = engine.stopping?

      handler.push(:CONT)
      wait_until(timeout: 1) { engine.state == "running" }
      resumed = engine.stopping?

      handler.push(:TERM)
      thread.join(1)
      expect([running, quiet, resumed]).to eq([false, true, false])
    end

    it "returns true once the engine shuts down" do
      thread = Thread.new { engine.run("jobs", {}) }
      wait_until(timeout: 1) { engine.running? }
      handler.push(:TERM)
      thread.join(1)

      expect(engine.stopping?).to be true
    end
  end

  describe "#run on TTIN" do
    let(:engine) { described_class.new }
    let(:signal_handler) { instance_double(Cosmo::Utils::Signal) }

    before do
      allow(Cosmo::Utils::Signal).to receive(:trap).and_return(signal_handler)
      allow(signal_handler).to receive(:wait).and_return("TTIN", "TERM")
      allow(Cosmo::Job::Processor).to receive(:run)
      allow_any_instance_of(Concurrent::AtomicBoolean).to receive(:false?).and_return(false)
      allow(engine).to receive(:shutdown)
    end

    it "logs every thread's backtrace and keeps running until a shutdown signal" do
      stuck = Thread.new { sleep }
      stuck.name = "stuck-worker"
      sleep 0.01 until stuck.status == "sleep"

      allow(Cosmo::Logger).to receive(:warn)

      engine.run("jobs", {})

      expect(Cosmo::Logger).to have_received(:warn).with(/Received TTIN/)
      expect(Cosmo::Logger).to have_received(:warn).with(/Thread tid=\w+ name=stuck-worker \[sleep\]\n.*:in .*sleep/m)
      expect(engine).to have_received(:shutdown).once
    ensure
      stuck&.kill
    end
  end

  describe "#drain_and_exit" do
    let(:engine) { described_class.new }
    let(:handler) { instance_double(Cosmo::Utils::Signal) }

    it "goes quiet and pushes :TERM back through the handler once the pool is idle" do
      pushed = Concurrent::IVar.new
      allow(pool).to receive(:wait_idle)
      allow(handler).to receive(:push) { |signal| pushed.set(signal) }

      engine.send(:drain_and_exit, handler)

      expect(engine.instance_variable_get(:@quiet).true?).to be true
      expect(pushed.value(1)).to eq(:TERM)
      expect(pool).to have_received(:wait_idle)
    end

    it "does not spawn a second waiter when already quiet" do
      engine.instance_variable_get(:@quiet).make_true
      expect(pool).not_to receive(:wait_idle)

      engine.send(:drain_and_exit, handler)
    end
  end

  describe "#shutdown" do
    let(:engine) { described_class.new }

    it "sets running to false" do
      expect(engine.instance_variable_get(:@running)).to receive(:make_false)
      engine.shutdown
    end

    it "shuts down thread pool" do
      expect(pool).to receive(:shutdown)
      engine.shutdown
    end

    it "waits for termination with timeout" do
      expect(pool).to receive(:wait_for_termination).with(10)
      engine.shutdown
    end

    it "reports stopping, then unregisters the heartbeat once the pool drains" do
      heartbeat = instance_double(Cosmo::Heartbeat)
      engine.instance_variable_set(:@heartbeat, heartbeat)
      expect(heartbeat).to(receive(:beat).ordered { expect(engine.state).to eq("stopping") })
      expect(pool).to receive(:wait_for_termination).ordered
      expect(heartbeat).to receive(:stop).ordered
      engine.shutdown
    end

    it "stops the HTTP server" do
      http_server = instance_double(Cosmo::HTTPServer)
      engine.instance_variable_set(:@http_server, http_server)
      expect(http_server).to receive(:stop)
      engine.shutdown
    end

    it "releases in-flight messages of every processor, then interrupts them, when the pool doesn't drain in time" do
      jobs = instance_double(Cosmo::Job::Processor)
      streams = instance_double(Cosmo::Stream::Processor)
      engine.instance_variable_set(:@processors, [jobs, streams])
      allow(pool).to receive(:wait_for_termination).and_return(false)
      expect(jobs).to receive(:release).ordered.and_return(1)
      expect(streams).to receive(:release).ordered.and_return(1)
      expect(jobs).to receive(:interrupt).with(described_class::INTERRUPT_TIMEOUT).ordered
      expect(streams).to receive(:interrupt).with(described_class::INTERRUPT_TIMEOUT).ordered
      engine.shutdown
    end

    it "releases and interrupts nothing when the pool drains in time" do
      processor = instance_double(Cosmo::Job::Processor)
      engine.instance_variable_set(:@processors, [processor])
      expect(processor).not_to receive(:release)
      expect(processor).not_to receive(:interrupt)
      engine.shutdown
    end
  end

  describe "#state" do
    let(:engine) { described_class.new }

    it "is stopping until processors are running" do
      expect(engine.state).to eq("stopping")
    end

    it "is running, or quiet while no new work is fetched" do
      engine.instance_variable_get(:@running).make_true
      expect(engine.state).to eq("running")

      engine.instance_variable_get(:@quiet).make_true
      expect(engine.state).to eq("quiet")
    end
  end

  describe "#busy" do
    let(:engine) { described_class.new }

    it "sums the threads processing messages across processors" do
      engine.instance_variable_set(:@processors, [instance_double(Cosmo::Job::Processor, busy: 2), instance_double(Cosmo::Stream::Processor, busy: 1)])
      expect(engine.busy).to eq(3)
    end
  end

  describe "#subscriptions" do
    let(:engine) { described_class.new }

    it "keys each running processor's subscriptions by its type" do
      job_processor = Cosmo::Job::Processor.allocate
      allow(job_processor).to receive(:subscriptions).and_return(%w[default scheduled])
      engine.instance_variable_set(:@processors, [job_processor])
      expect(engine.subscriptions).to eq(jobs: %w[default scheduled])
    end
  end
end

# frozen_string_literal: true

require "tmpdir"

RSpec.describe Cosmo::CLI do
  subject(:cli) { described_class.new }

  let(:config_file) { File.expand_path("../../fixtures/test_config.yml", __dir__) }

  before do
    allow(Cosmo::Config).to receive(:load)
    allow(Cosmo::Engine).to receive(:run)
  end

  describe ".run" do
    it "creates new instance and calls run" do
      expect(described_class.instance).to receive(:run)
      described_class.run
    end
  end

  describe ".instance" do
    it "returns singleton instance" do
      instance1 = described_class.instance
      instance2 = described_class.instance
      expect(instance1).to be(instance2)
    end
  end

  describe "#run" do
    before do
      allow(ARGV).to receive(:shift).and_return("jobs")
      allow(cli).to receive(:boot_application)
      allow(cli).to receive(:require_path)
    end

    it "parses flags and runs engine" do
      ARGV.replace([])
      expect(cli).to receive(:load_config).with(anything)
      expect(cli).to receive(:require_path).with(nil)
      expect(Cosmo::Engine).to receive(:run).with("jobs", {})

      # Suppress banner output
      expect { cli.run }.to output(anything).to_stdout
    end

    it "hands the jobs stream filter and scheduler switch to the engine" do
      ARGV.replace(%w[jobs --stream critical --stream high --no-scheduler])
      allow(ARGV).to receive(:shift).and_call_original
      allow(Cosmo::Config).to receive(:dig).with(:consumers, :jobs).and_return({ critical: {}, high: {} })
      expect(Cosmo::Engine).to receive(:run).with("jobs", { streams: %w[critical high], scheduler: false })

      expect { cli.run }.to output(anything).to_stdout
    end

    it "rejects an unknown job stream before booting the application" do
      ARGV.replace(%w[jobs --stream nope])
      allow(ARGV).to receive(:shift).and_call_original
      allow(Cosmo::Config).to receive(:dig).with(:consumers, :jobs).and_return({ default: {} })
      expect(cli).not_to receive(:boot_application)
      expect(Cosmo::Engine).not_to receive(:run)

      expect { cli.run }.to raise_error(SystemExit).and output(/Unknown job stream `nope`/).to_stderr
    end

    it "does not apply the jobs stream filter to the streams command" do
      ARGV.replace(%w[streams])
      ENV["COSMO_JOBS_STREAMS"] = "nope"
      allow(ARGV).to receive(:shift).and_call_original
      expect(Cosmo::Engine).to receive(:run).with("streams", {})

      expect { cli.run }.to output(anything).to_stdout
    ensure
      ENV.delete("COSMO_JOBS_STREAMS")
    end

    context "with the setup flag" do
      before do
        ARGV.replace(%w[-S])
        allow(ARGV).to receive(:shift).and_call_original
        allow(cli).to receive(:load_config)
        allow(cli).to receive(:exit)
        allow(Cosmo::Client.instance).to receive(:setup_stream)
        allow(Cosmo::Config).to receive(:[]).with(:setup).and_return(setup)
        allow(Cosmo::Config).to receive(:dig).with(:setup, :cron).and_return(nil)
        allow(Cosmo::API::Stats::Totals).to receive(:setup!)
        allow(Cosmo::API::Cron.instance).to receive(:sync!).and_return([])
      end

      let(:setup) { { jobs: { default: {}, low: {} }, streams: { events: {} } } }

      it "prints every stream type on its own line" do
        expect { cli.run }.to output(
          "Stream is ready: default, low\nStream is ready: events\n" \
          "Service streams are ready: scheduled, dead\nCosmo streams set up successfully.\n"
        ).to_stdout
      end

      it "sets up the service streams" do
        expect(Cosmo::Client.instance).to receive(:setup_stream).with("scheduled", hash_including(allow_msg_schedules: true))
        expect(Cosmo::Client.instance).to receive(:setup_stream).with("dead", hash_including(retention: "workqueue"))
        expect(Cosmo::API::Stats::Totals).to receive(:setup!)
        expect { cli.run }.to output(anything).to_stdout
      end

      it "removes the static schedules when setup.cron is missing" do
        allow(Cosmo::API::Cron.instance).to receive(:sync!).with({}).and_return(%w[cosmo.cron.default.my_job.daily])

        expect { cli.run }.to output(
          "Stream is ready: default, low\nStream is ready: events\n" \
          "Service streams are ready: scheduled, dead\n" \
          "Removed cron schedule: cosmo.cron.default.my_job.daily\n" \
          "Cron sync complete: 0 schedule(s) registered, 1 removed\n" \
          "Cosmo streams and cron schedules set up successfully.\n"
        ).to_stdout
      end

      context "with --no-cron" do
        before do
          ARGV.replace(%w[-S --no-cron])
          allow(Cosmo::Config).to receive(:dig).with(:setup, :cron).and_return({ daily: { class: "MyJob", cron: "0 0 * * *" } })
        end

        it "does not sync cron schedules" do
          expect(Cosmo::API::Cron.instance).not_to receive(:sync!)
          expect { cli.run }.to output(anything).to_stdout
        end
      end

      context "with cron schedules" do
        let(:schedules) { { daily: { class: "MyJob", schedule: "0 0 * * *", stream: "default" } } }

        before do
          allow(Cosmo::Config).to receive(:dig).with(:setup, :cron).and_return(schedules)
          allow(Cosmo::API::Cron.instance).to receive(:sync!).with(schedules).and_return(%w[cosmo.cron.low.my_job.daily])
        end

        it "prints each removed schedule and the sync summary" do
          expect { cli.run }.to output(
            "Stream is ready: default, low\nStream is ready: events\n" \
            "Service streams are ready: scheduled, dead\n" \
            "Removed cron schedule: cosmo.cron.low.my_job.daily\n" \
            "Cron sync complete: 1 schedule(s) registered, 1 removed\n" \
            "Cosmo streams and cron schedules set up successfully.\n"
          ).to_stdout
        end
      end

      context "without streams to set up" do
        let(:setup) { { cron: { daily: {} } } }

        it "prints no leading blank line" do
          expect { cli.run }.to output(
            "Service streams are ready: scheduled, dead\nCosmo streams set up successfully.\n"
          ).to_stdout
        end

        it "prints no service streams when they are all turned off" do
          Cosmo.configure do |config|
            config.scheduled.enabled = false
            config.dead.enabled = false
          end

          expect { cli.run }.to output("Cosmo streams set up successfully.\n").to_stdout
        end
      end
    end

    context "with the init flag" do
      around { |example| Dir.mktmpdir { |dir| Dir.chdir(dir) { example.run } } }

      before do
        ARGV.replace(%w[--init])
        allow(ARGV).to receive(:shift).and_call_original
        allow(cli).to receive(:exit)
      end

      it "writes Cosmo's defaults to config/cosmo.yml" do
        expect { cli.run }.to output("Created config/cosmo.yml with Cosmo's defaults\n").to_stdout
        expect(File.read("config/cosmo.yml")).to eq(File.read(Cosmo::Config::DEFAULTS_FILE))
      end

      it "leaves an existing config/cosmo.yml alone" do
        FileUtils.mkdir_p("config")
        File.write("config/cosmo.yml", "concurrency: 5\n")

        expect(cli).to receive(:abort).with("config/cosmo.yml already exists")
        cli.run
        expect(File.read("config/cosmo.yml")).to eq("concurrency: 5\n")
      end
    end
  end

  describe "#parse (private)" do
    it "parses concurrency flag" do
      ARGV.replace(%w[-c 5 jobs])
      flags, command, _options = cli.send(:parse)
      expect(flags[:concurrency]).to eq(5)
      expect(command).to eq("jobs")
    end

    it "parses config flag" do
      ARGV.replace(%w[-C /path/to/config.yml jobs])
      flags, command, _options = cli.send(:parse)
      expect(flags[:config_file]).to eq("/path/to/config.yml")
      expect(command).to eq("jobs")
    end

    it "parses require flag" do
      ARGV.replace(%w[-r /path/to/require jobs])
      flags, command, _options = cli.send(:parse)
      expect(flags[:require]).to eq("/path/to/require")
      expect(command).to eq("jobs")
    end

    it "parses timeout flag" do
      ARGV.replace(%w[-t 30 jobs])
      flags, command, _options = cli.send(:parse)
      expect(flags[:timeout]).to eq(30)
      expect(command).to eq("jobs")
    end
  end

  describe "#load_config (private)" do
    it "raises error when config file does not exist" do
      expect { cli.send(:load_config, { config_file: "/nonexistent.yml" }) }.to raise_error(Cosmo::ConfigNotFoundError)
    end

    it "loads config when file exists" do
      allow(File).to receive(:exist?).with(config_file).and_return(true)
      expect(Cosmo::Config).to receive(:load).with(config_file, overrides: {})
      cli.send(:load_config, { config_file: config_file })
    end

    it "tries default path when no path provided" do
      default_path = File.expand_path(Cosmo::Config::DEFAULT_PATH)
      allow(File).to receive(:exist?).with(default_path).and_return(false)
      expect(Cosmo::Config).to receive(:load).with(nil, overrides: {})
      cli.send(:load_config, {})
    end

    it "passes the command-line flags as overrides of the config file" do
      allow(File).to receive(:exist?).and_return(false)
      expect(Cosmo::Config).to receive(:load).with(nil, overrides: { concurrency: 5, timeout: 60, http: { port: 9090 } })
      cli.send(:load_config, { concurrency: 5, timeout: 60, http_port: 9090 })
    end
  end

  describe "#require_files (private)" do
    it "requires directory of files" do
      dir = File.expand_path("../../fixtures", __dir__)
      allow(File).to receive(:directory?).with(dir).and_return(true)
      allow(Dir).to receive(:[]).with("#{dir}/**/*.rb").and_return(["#{dir}/file1.rb", "#{dir}/file2.rb"])
      expect(cli).to receive(:require).with("#{dir}/file1.rb")
      expect(cli).to receive(:require).with("#{dir}/file2.rb")
      cli.send(:require_files, dir)
    end

    it "requires single file" do
      file = "/path/to/file.rb"
      allow(File).to receive(:directory?).with(File.expand_path(file)).and_return(false)
      expect(cli).to receive(:require).with(File.expand_path(file))
      cli.send(:require_files, file)
    end

    it "does nothing when path is nil" do
      expect(cli).not_to receive(:require)
      cli.send(:require_path, nil)
    end
  end

  describe "#boot_application (private)" do
    it "requires config/boot.rb when it exists" do
      boot_path = File.expand_path("config/boot.rb")
      environment_path = File.expand_path("config/environment.rb")
      allow(File).to receive(:exist?).with(boot_path).and_return(true)
      allow(File).to receive(:exist?).with(environment_path).and_return(false)
      expect(cli).to receive(:require).with(boot_path)
      cli.send(:boot_application)
    end

    it "requires config/environment.rb when it exists" do
      boot_path = File.expand_path("config/boot.rb")
      environment_path = File.expand_path("config/environment.rb")
      allow(File).to receive(:exist?).with(boot_path).and_return(false)
      allow(File).to receive(:exist?).with(environment_path).and_return(true)
      expect(cli).to receive(:require).with(environment_path)
      cli.send(:boot_application)
    end

    it "does nothing when files don't exist" do
      allow(File).to receive(:exist?).and_return(false)
      expect(cli).not_to receive(:require)
      cli.send(:boot_application)
    end
  end

  describe "#require_path (private)" do
    it "requires provided path and skips default directories" do
      expect(cli).to receive(:require_files).with("/path/to/file.rb")
      expect(File).not_to receive(:directory?).with("app/streams")
      cli.send(:require_path, "/path/to/file.rb")
    end

    it "requires app/streams directory by default when it exists" do
      allow(File).to receive(:directory?).with("app/streams").and_return(true)
      expect(cli).to receive(:require_files).with("app/streams")
      cli.send(:require_path, nil)
    end

    it "does nothing when no path provided and app/streams doesn't exist" do
      allow(File).to receive(:directory?).with("app/streams").and_return(false)
      expect(cli).not_to receive(:require_files)
      cli.send(:require_path, nil)
    end
  end

  describe "#options_parser (private)" do
    it "returns parser for jobs command" do
      options = {}
      parser = cli.send(:options_parser, "jobs", options)
      expect(parser).to be_a(OptionParser)
    end

    it "returns parser for streams command" do
      options = {}
      parser = cli.send(:options_parser, "streams", options)
      expect(parser).to be_a(OptionParser)
    end

    it "parses --streams flag for jobs command" do
      options = {}
      parser = cli.send(:options_parser, "jobs", options)
      parser.parse!(%w[--streams default,high])
      expect(options[:streams]).to eq(%w[default high])
    end

    it "parses --processors flag for streams command" do
      options = {}
      parser = cli.send(:options_parser, "streams", options)
      parser.parse!(%w[--processors ProcessorOne,ProcessorTwo])
      expect(options[:processors]).to eq(%w[ProcessorOne ProcessorTwo])
    end

    it "returns parser for actions command" do
      options = {}
      parser = cli.send(:options_parser, "actions", options)
      expect(parser).to be_a(OptionParser)
    end

    it "returns nil for unknown command" do
      options = {}
      parser = cli.send(:options_parser, "unknown", options)
      expect(parser).to be_nil
    end
  end

  describe ".banner" do
    it "returns ASCII art banner" do
      banner = described_class.banner
      expect(banner).to be_a(String)
      expect(banner).not_to be_empty
    end
  end
end

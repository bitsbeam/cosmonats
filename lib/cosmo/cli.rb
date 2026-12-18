# frozen_string_literal: true

require "yaml"
require "optparse"
require "fileutils"

module Cosmo
  # rubocop:disable-next Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/BlockLength
  class CLI
    # Runs the +cosmo+ command on the shared {CLI}, as +bin/cosmo+ does.
    #
    # @return [void]
    def self.run
      instance.run
    end

    # The shared CLI, so the heartbeat can read the arguments the process was started with.
    #
    # @return [CLI]
    def self.instance
      @instance ||= new
    end

    # @return [Array<String>, nil] the arguments the process was started with, before parsing consumed them
    attr_reader :argv

    # Parses the command line, then runs +--init+ or +--setup+, or loads the config and the app and starts the {Engine}.
    #
    # @return [void]
    def run
      @argv = ARGV.dup
      flags, command, options = parse
      return run_init if flags[:init]
      return run_setup(flags) if flags[:setup]

      load_config(flags)
      Engine.processors_for(command).each { _1.validate_options!(options) }
      puts self.class.banner
      boot_application
      require_path(flags[:require])
      Engine.run(command, options)
    rescue Error => e
      abort e.message
    end

    private

    def parse
      flags = {}
      parser = flags_parser(flags)
      parser.order!

      options = {}
      command = ARGV.shift
      parser = options_parser(command, options)
      parser&.order!

      [flags, command, options]
    end

    def load_config(flags)
      path = flags[:config_file]
      raise ConfigNotFoundError, path if path && !File.exist?(path)

      unless path
        # Try default path
        default_path = File.expand_path(Config::DEFAULT_PATH)
        path = default_path if File.exist?(default_path)
      end

      overrides = { concurrency: flags[:concurrency], timeout: flags[:timeout] }.compact
      overrides[:http] = { port: flags[:http_port] } if flags[:http_port]
      Config.load(path, overrides:)
    end

    def run_init
      path = File.expand_path(Config::DEFAULT_PATH)
      raise Error, "#{Config::DEFAULT_PATH} already exists" if File.exist?(path)

      FileUtils.mkdir_p(File.dirname(path))
      FileUtils.cp(Config::DEFAULTS_FILE, path)
      puts "Created #{Config::DEFAULT_PATH} with Cosmo's defaults"
      exit(0)
    end

    def run_setup(flags)
      load_config(flags)
      boot_application

      Config[:setup]&.each do |type, configs|
        next if type == :cron

        first_line = true
        configs.each do |name, config|
          meta = { metadata: { "_cosmo.type" => "jobs" } } if type == :jobs
          Client.instance.setup_stream(name.to_s, config.merge(Hash(meta)))
          first_line ? print("Stream is ready: #{name}") : print(", #{name}")
          first_line = false
        end
        puts unless first_line
      end

      services = Services.setup!
      puts "Service streams are ready: #{services.join(", ")}" if services.any?

      schedules = Config.dig(:setup, :cron) unless flags[:cron] == false
      if schedules
        removed = API::Cron.instance.sync!(schedules)
        removed.each { puts "Removed cron schedule: #{_1}" }
        puts "Cron sync complete: #{schedules.size} schedule(s) registered, #{removed.size} removed"
      end

      puts "Cosmo streams#{" and cron schedules" if schedules} set up successfully."
      exit(0)
    end

    def boot_application
      boot_path = File.expand_path("config/boot.rb")
      require boot_path if File.exist?(boot_path)

      environment_path = File.expand_path("config/environment.rb")
      require environment_path if File.exist?(environment_path)

      # Ensure the ActiveJob integration is loaded when ActiveJob is present
      # but was not already pulled in by the app (e.g. non-Rails setup or the Railtie hasn't fired yet at this point).
      require "cosmo/active_job" if defined?(::ActiveJob) && !defined?(Cosmo::ActiveJobAdapter::Executor)
    end

    def require_path(path)
      if path
        require_files(path)
        return # If a path is provided don't load default dirs.
      end

      # Load files from app/streams if they exist.
      # Streams are always eagerly loaded since they register classes to process events.
      require_files("app/streams") if File.directory?("app/streams")
    end

    def flags_parser(flags)
      OptionParser.new do |o|
        o.banner = "Usage: cosmo [flags] [command] [options]"
        o.separator ""
        o.separator "Command:"
        o.separator "  jobs      Run jobs"
        o.separator "  streams   Run streams"
        o.separator "  actions   Run actions"
        o.separator ""
        o.separator "Flags:"

        o.on "-c", "--concurrency INT", Integer, "Threads to use" do |arg|
          flags[:concurrency] = arg
        end

        o.on "-r", "--require PATH|DIR", "Location of files to require" do |arg|
          flags[:require] = arg
        end

        o.on "-t", "--timeout NUM", Integer, "Shutdown timeout" do |arg|
          flags[:timeout] = arg
        end

        o.on "-p", "--http-port INT", Integer, "Start HTTP server with /health endpoint on port" do |arg|
          flags[:http_port] = arg
        end

        o.on "-C", "--config PATH", "Path to config file" do |arg|
          flags[:config_file] = arg
        end

        o.on "-S", "--setup", "Create/update streams and sync cron schedules, then exit" do
          flags[:setup] = true
        end

        o.on "--no-cron", "With --setup, skip syncing cron schedules" do
          flags[:cron] = false
        end

        o.on "--init", "Write #{Config::DEFAULT_PATH} with Cosmo's defaults, then exit" do
          flags[:init] = true
        end

        o.on_tail "-v", "--version", "Print version" do
          puts "Cosmo #{VERSION}"
          exit(0)
        end

        o.on_tail "-h", "--help", "Show help" do
          puts o
          exit(0)
        end
      end
    end

    def options_parser(command, options) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize
      case command
      when "jobs"
        OptionParser.new do |o|
          o.banner = "Usage: cosmo jobs [options]"

          o.on "--streams NAMES", "Only subscribe to these job streams (comma-separated), instead of all configured streams" do |arg|
            options[:streams] = Array(options[:streams]) | arg.split(",")
          end

          o.on "--stream NAME", "Same as --streams, for a single job stream" do |arg|
            options[:streams] = Array(options[:streams]) | [arg]
          end

          o.on "--[no-]scheduler", "Dispatch scheduled jobs (default: yes)" do |arg|
            options[:scheduler] = arg
          end

          o.on "--subject NAME", "Job's subject" do |arg|
            options[:subject] = arg
          end
        end
      when "streams"
        OptionParser.new do |o|
          o.banner = "Usage: cosmo streams [options]"
          o.separator ""
          o.separator "  [m] many processors can be specified, in that case single options [1] are ignored"
          o.separator "  [1] options work only for a single processor"
          o.separator ""

          o.on "--processors NAMES", "[m] Specify processors names with comma" do |arg|
            options[:processors] = arg.split(",")
          end

          o.on "--stream NAME", "[1] Specify stream name" do |arg|
            options[:stream] = arg
          end

          o.on "--subject NAME", "[1] Specify subject name" do |arg|
            options[:subject] = arg
          end

          o.on "--consumer_name NAME", "[1] Specify consumer name" do |arg|
            options[:consumer_name] = arg
          end

          o.on "--batch_size NUM", Integer, "[1] Number of messages in the batch" do |arg|
            options[:batch_size] = arg
          end
        end
      when "actions"
        OptionParser.new do |o|
          o.banner = "Usage: cosmo actions [options]"

          o.on "-n", "--nop", "Do nothing and exit" do
            exit(0)
          end
        end
      end
    end

    def require_files(path)
      path = File.expand_path(path)

      if File.directory?(path)
        files = Dir["#{path}/**/*.rb"]
        files.each { |f| require f }
        return
      end

      require path
    end

    # The Cosmonats ASCII logo, printed when the CLI starts.
    #
    # @return [String] the logo printed on start
    # rubocop:disable-next Layout/TrailingWhitespace,Lint/IneffectiveAccessModifier
    def self.banner
      <<-TEXT
                    .#%+:                                                  
                     ==-.                                       +.         
                       +:  .::::.                              :*-         
                     .=%%%%%%%%%%%%%#-                                     
                  .#%%%%%%%%##*+===+*#%%:                                  
                :##%%%%#:  :-::...::::. -%.                                
               +%%%**  :.             :+. -=.%:                         -  
              *%%%%: .-%%%#             ++ ---%.    -=                :==- 
              :%%%-  *%%%%               *- %:#+   =%%%.             .====:
          .%@%+.##.  #%%:                -+ =-=-    *%%:  .            :=  
          =*%%%=-#.                      :: =-:     *%-%%%%%#              
          .%=##* #-                         %.     :%%-+++%%%:             
           +=*+= +%.                      .*.   .=+.%%-#%%#*+:             
            ===: =*%=                   .*+  *%+%%% -%*:%%%%%:       .     
                 =***%*.            .:#*:  .%%*+%%%#.+%+. .          =     
           -%#-:        -*########+   .:   +%%%=%%%*++:                    
        .##:---.  :%%-  *: +%%%%%%%%%%%##. -#%%*= =-                       
         *#:-: :%%%%+%%= --%%#. -#%%%%+=#-   =:            .:::::::::::::: 
         :#- =%%%%%%%+++. +*%=-%%%%#-..       ..:::::::::::::..            
            +***+:=***::  ==:.      ....::..                               
         -%%%%%+%%-         ....               .     +##%%=  .#%%%%%%%#.   
        .%%%%##=%%-               :+#%%%#. *%%%%+   -%%%%%= .%%%%%%%%%%%   
         -+--         -=#%#+:   +%%%%%%%#. *%%%%%+  #%%%%%= =%%%*   %%%%.  
           .-+###.  *%%%%%%%%+ -%%%%+.     *%%%%%%:*%%%%%%+ -%%%*   %%%%.  
        .*%%%%%%%  %%%%+.=%%%# =%%%%-      *%%%%%%%%%%*%%%+ -%%%*   %%%%.  
       =%%%%%#=:. :%%%#  .%%%#  #%%%%%%%:  +%%%-*%%%%:=%%%+ -%%%*   %%%%.  
      -%%%%-      .%%%#   %%%%    .#%%%%%= +%%%- #%%= -%%%+ -%%%*  .%%%%.  
      *%%%#       .%%%#.  %%%%       +%%%* +%%%-      -%%%+  #%%%###%%%*   
      %%%%*        %%%#.  #%%%..****#####- =###-      -###+   =######*.    
      #%%%#        #%%%*+*#%%* .########:  =#*=:                           
      +%%%%-   .=+ .########=   :----.           .:::--====++++********### 
      .#%#########:  :==-:          ..:--=====---::::..                    
       .########+.         .:--=--::.                                      
          :--.       .---:.                                                
                 :.                                                        
      TEXT
    end
  end
end

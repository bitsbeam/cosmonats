# frozen_string_literal: true

require "yaml"
require "forwardable"
require "cosmo/config/settings"

module Cosmo
  # Cosmo's configuration: the YAML settings as a Hash, plus the settings made in Ruby with {Cosmo.configure}.
  class Config < ::Hash
    # Nanoseconds in a second.
    NANO = 1_000_000_000
    # Where Cosmo looks for the config file.
    DEFAULT_PATH = "config/cosmo.yml"
    # The built-in defaults, which the user's file is merged over.
    DEFAULTS_FILE = File.expand_path(DEFAULT_PATH, __dir__)
    # Streams Cosmo sets up itself, which the YAML can't define.
    SERVICE_STREAMS = %i[scheduled dead].freeze
    # Keys whose value can be a list of groups, flattened when read.
    GROUPED = [%i[consumers jobs], %i[setup cron]].freeze

    class << self
      extend Forwardable

      delegate %i[[] fetch dig load server_middleware client_middleware error_handlers services scheduled dead batches waits metrics web] => :instance
    end

    # Converts seconds to the nanoseconds NATS expects for durations such as +max_age+ and a nak delay.
    #
    # @param seconds [Numeric]
    # @return [Integer] nanoseconds
    def self.to_ns(seconds)
      (seconds.to_f * NANO).to_i
    end

    # Parses the YAML file at +path+ without normalizing it, only flattening grouped job consumers.
    #
    # @param path [String]
    # @return [Hash]
    # @raise [ConfigError] when grouped job consumers are malformed or repeat a stream
    def self.read(path)
      Utils::Hash.symbolize_keys!(YAML.load_file(path, aliases: true) || {}).tap { flatten_groups!(_1) }
    end

    # Flattens +consumers.jobs+ and +setup.cron+ given as an array of groups (hashes of entries) into one hash, in
    # place. Groups only organize the file: their order and boundaries are dropped.
    #
    # @param config [Hash]
    # @return [void]
    # @raise [ConfigError] when a group is not a hash or a name appears in more than one group
    def self.flatten_groups!(config)
      GROUPED.each do |path|
        groups = config.dig(*path)
        next unless groups.is_a?(::Array)

        key = path.join(".")
        config.dig(*path[0..-2])[path.last] = groups.each_with_object({}) do |group, entries|
          raise ConfigError, "`#{key}` groups must be hashes of entries, got #{group.inspect}" unless group.is_a?(::Hash)

          repeated = entries.keys & group.keys
          raise ConfigError, "`#{key}.#{repeated.first}` appears in more than one group" if repeated.any?

          entries.merge!(group)
        end
      end
    end

    # Reads and normalizes one config file on its own, without merging it over the built-in defaults.
    #
    # @param path [String]
    # @return [Hash] the file's config, normalized
    def self.parse_file(path)
      read(path).tap { normalize!(_1) }
    end

    # The built-in {DEFAULTS_FILE} with +user+ deep-merged over it. Job streams are the one list that is not merged:
    # a user who lists any in +setup.jobs+ gets exactly those, and the built-in +default+ stream and consumer go away.
    # Without +setup.jobs+, +consumers.jobs.default+ still tunes the built-in consumer.
    #
    # @param user [Hash] a parsed config file, not yet normalized
    # @return [Hash] the normalized effective config
    # @raise [ConfigError] when +user+ configures something Cosmo.configure owns
    def self.build(user)
      validate!(user)
      defaults = read(DEFAULTS_FILE)
      if user.dig(:setup, :jobs)
        defaults[:setup].delete(:jobs)
        defaults[:consumers].delete(:jobs)
      end
      Utils::Hash.deep_merge(defaults, user).tap { normalize!(_1) }
    end

    # Rejects a config file that sets what only +Cosmo.configure+ may set, with a message saying where it moved.
    #
    # @param config [Hash] a parsed config file
    # @return [void]
    # @raise [ConfigError] when +config+ sets a service stream or +batch_expiry+, which Cosmo.configure owns, or
    #   +lanes+ that is not a positive integer
    def self.validate!(config)
      validate_lanes!(config)
      %i[setup consumers].each do |section|
        jobs = config.dig(section, :jobs)
        name = SERVICE_STREAMS.find { jobs.is_a?(::Hash) && jobs.key?(_1) }
        next unless name

        raise ConfigError, "`#{section}.jobs.#{name}` is a Cosmo service stream: remove it from cosmo.yml " \
                           "and tune it with Cosmo.configure { |config| config.#{name} }"
      end
      return unless config.key?(:batch_expiry)

      raise ConfigError, "`batch_expiry` moved out of cosmo.yml: Cosmo.configure { |config| config.batches.expiry = ... }"
    end

    # Checks the +lanes+ of every job consumer before it is used to build consumer names and subjects.
    #
    # @param config [Hash] a parsed config file
    # @return [void]
    # @raise [ConfigError] when a job consumer's +lanes+ is not a positive integer
    def self.validate_lanes!(config)
      jobs = config.dig(:consumers, :jobs)
      return unless jobs.is_a?(::Hash)

      jobs.each do |stream_name, c|
        lanes = c[:lanes] if c.is_a?(::Hash)
        next if lanes.nil? || (lanes.is_a?(Integer) && lanes.positive?)

        raise ConfigError, "`consumers.jobs.#{stream_name}.lanes` must be a positive integer, got #{lanes.inspect}"
      end
    end

    # Parses durations (+max_age+ and +duplicate_window+ into nanoseconds) and interpolates +%{name}+ in subjects, in place.
    #
    # @param config [Hash]
    # @return [void]
    def self.normalize!(config) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
      Utils::Hash.symbolize_keys!(config)

      config[:timeout] = Utils::Duration.parse(config[:timeout]) if config[:timeout]

      config[:consumers]&.each_key do |name|
        config[:consumers][name].each do |stream_name, c|
          next unless c

          c[:ack_wait] = Utils::Duration.parse(c[:ack_wait]) if c[:ack_wait]
          c[:subject] = format(c[:subject], { name: stream_name }) if c[:subject]
          c[:subjects] = c[:subjects].map { |s| format(s, name: stream_name) } if c[:subjects]
        end
      end

      config[:setup]&.each_key do |type|
        next if type == :cron

        config[:setup][type]&.each_key do |name|
          c = config[:setup][type][name]
          c[:max_age] = to_ns(Utils::Duration.parse(c[:max_age])) if c[:max_age]
          c[:duplicate_window] = to_ns(Utils::Duration.parse(c[:duplicate_window])) if c[:duplicate_window]
          c[:subjects] = c[:subjects].map { |s| format(s, name: name) } if c[:subjects]
        end
      end
    end

    # The consumer delivery options for a stream processor's +start_position+.
    #
    # @param start_position [Symbol, String, Time, nil] +:last+, +:new+, a start time, or anything else for every message
    # @return [Hash]
    def self.deliver_policy(start_position)
      case start_position
      when "last", :last
        { deliver_policy: "last" }
      when "new", :new
        { deliver_policy: "new" }
      when Time
        { deliver_policy: "by_start_time", opt_start_time: start_position.iso8601 }
      when String
        { deliver_policy: "by_start_time", opt_start_time: start_position }
      else
        { deliver_policy: "all" }
      end
    end

    # The one config of the process, which {#load} fills and +Cosmo.configure+ yields.
    #
    # @return [Config]
    def self.instance
      @instance ||= new
    end

    # Registrations made at runtime rather than read from YAML, e.g. the stream classes under +:streams+.
    #
    # @return [Hash]
    def self.internal
      @internal ||= {}
    end

    # Replaces the contents with {.build} of the file at +path+ (or of no file), with +overrides+ merged over it, so
    # command-line flags win over the file.
    #
    # @param path [String, nil]
    # @param overrides [Hash, nil] e.g. +{ concurrency: 5 }+
    # @return [void]
    def load(path = nil, overrides: nil)
      user = path ? self.class.read(path) : {}
      replace(self.class.build(Utils::Hash.deep_merge(user, Hash(overrides))))
    end

    # Settings shared by Cosmo's own streams and KV buckets, such as their replica count. Set from +Cosmo.configure+.
    #
    # @return [Services]
    def services
      @services ||= Services.new(num_replicas: 1)
    end

    # Settings of the +scheduled+ stream that delayed jobs and crons go through. On by default.
    #
    # @return [Scheduled]
    def scheduled
      @scheduled ||= Scheduled.new(enabled: true)
    end

    # Settings of the +dead+ stream that holds given-up jobs: on by default, keeping them for 7 days, at most 10,000.
    #
    # @return [Dead]
    def dead
      @dead ||= Dead.new(enabled: true, max_age: 7 * 86_400, max_msgs: 10_000, max_bytes: -1)
    end

    # Batch settings: +expiry+ is how long an unfinished batch's state is kept, 3 days by default.
    #
    # @return [Batches]
    def batches
      @batches ||= Batches.new(expiry: 3 * 86_400)
    end

    # Wait settings, see {Waits}: an +await+ without +timeout:+ waits at most +max_wait+, and an unread signal is kept
    # for +signal_ttl+, both 30 days by default.
    #
    # @return [Waits]
    def waits
      @waits ||= Waits.new(max_wait: "30d", signal_ttl: "30d")
    end

    # Job metrics settings: on by default, kept for 30 days, shown on the web UI's Metrics tab.
    #
    # @return [Metrics]
    def metrics
      @metrics ||= Metrics.new(enabled: true, retention: "30d")
    end

    # Web UI settings: +jid_link+ and +bid_link+ turn job and batch ids into links to your own pages.
    #
    # @return [WebUI]
    def web
      @web ||= WebUI.new(jid_link: nil, bid_link: nil)
    end

    # Callables given every error Cosmo rescues: failed jobs and stream batches, fetch and scheduler errors, rejected
    # messages. Each is called with +(error, context)+, +context+ being a Hash with a +:source+ (+:job+, +:stream+,
    # +:fetch+, +:scheduler+, +:reject+, +:retry_in+, +:limit+) and what is known there, e.g. a job's payload.
    #
    #   Cosmo.configure do |config|
    #     config.error_handlers << ->(error, context) { Honeybadger.notify(error, context: context) }
    #   end
    #
    # @return [Array<#call>]
    def error_handlers
      @error_handlers ||= []
    end

    # The logger Cosmo writes to: stdout unless {#logger=} replaced it.
    #
    # @return [::Logger] the logger Cosmo writes to, see {Logger.instance}
    def logger
      Logger.instance
    end

    # Replaces Cosmo's stdout logger, e.g. with +Rails.logger+. Give it +Cosmo::Logger::SimpleFormatter.new+ to keep
    # Cosmo's +jid+/+elapsed+ context in each line.
    #
    # @param logger [::Logger]
    # @return [void]
    def logger=(logger)
      Logger.instance = logger
    end

    # Ignored when +COSMO_LOG_LEVEL+ is set, which always wins.
    #
    # @param level [Symbol, String, Integer] +:trace+, +:debug+, +:info+, +:warn+, +:error+, or +:fatal+
    # @return [void]
    def log_level=(level)
      Logger.level = level
    end

    # The chain every job execution runs through, starting with the built-in {Middleware::Limit},
    # {Middleware::Totals}, and {Middleware::Metrics}. It lives outside the loaded YAML, so {#load} keeps it. Register middleware
    # at boot, before workers start:
    #
    #   Cosmo.configure do |config|
    #     config.server_middleware do |chain|
    #       chain.add MyMiddleware
    #     end
    #   end
    #
    # @yieldparam chain [Middleware::Chain]
    # @return [Middleware::Chain]
    def server_middleware
      @server_middleware ||= Middleware::Chain.new do |chain|
        chain.add Middleware::Limit
        chain.add Middleware::Totals
        chain.add Middleware::Metrics
      end
      yield @server_middleware if block_given?
      @server_middleware
    end

    # The chain every job enqueue runs through, empty by default. A middleware is called with
    # +(job_class_name, payload, stream)+ around the publish: it may change +payload+ (the Hash that gets published),
    # or not yield to stop the publish, so +perform_async+ returns +nil+. +stream+ is the stream the job runs on.
    #
    #   Cosmo.configure do |config|
    #     config.client_middleware { |chain| chain.add RequestIdMiddleware }
    #   end
    #
    # @yieldparam chain [Middleware::Chain]
    # @return [Middleware::Chain]
    def client_middleware
      @client_middleware ||= Middleware::Chain.new
      yield @client_middleware if block_given?
      @client_middleware
    end
  end
end

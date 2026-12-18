# frozen_string_literal: true

require "cosmo/utils"
require "cosmo/client"
require "cosmo/publisher"
require "cosmo/processor"
require "cosmo/version"
require "cosmo/config"
require "cosmo/logger"
require "cosmo/job"
require "cosmo/batch"
require "cosmo/workflow"
require "cosmo/chain"
require "cosmo/continuable"
require "cosmo/stream"
require "cosmo/cli"
require "cosmo/heartbeat"
require "cosmo/engine"
require "cosmo/api"
require "cosmo/middleware"
require "cosmo/services"
require "cosmo/railtie" if defined?(Rails::Railtie)

# Background jobs and stream processing on NATS JetStream.
module Cosmo
  # Optional, requires rack
  autoload :Web, "cosmo/web"
  # Optional, requires rack and webrick gems. Loaded only when an HTTP port is configured.
  autoload :HTTPServer, "cosmo/http_server"

  # Programmatic setup, typically from an initializer:
  #
  #   Cosmo.configure do |config|
  #     config.logger = Rails.logger
  #     config.log_level = :debug
  #     config.server_middleware { |c| c.add MyMiddleware }
  #   end
  #
  # @yieldparam config [Config] the {Config} singleton
  # @return [void]
  def self.configure
    yield Config.instance
  end

  # Hands +error+ to every handler in {Config#error_handlers}. A handler that raises is logged and skipped, so error
  # reporting never breaks processing.
  #
  # @param error [Exception]
  # @param context [Hash] where it happened, see {Config#error_handlers}
  # @return [void]
  def self.handle_error(error, context)
    Config.error_handlers.each do |handler|
      handler.call(error, context)
    rescue StandardError => e
      Logger.error "Error handler failed: #{e.class}: #{e.message}"
    end
  end

  # The base of every error Cosmo raises.
  class Error < StandardError; end

  # An argument Cosmo can't work with, such as an unknown job option.
  class ArgumentError < Error; end

  # A method a subclass must define.
  class NotImplementedError < Error; end

  # A configuration that can't be used, such as a reserved stream in the YAML.
  class ConfigError < Error; end

  # The config file passed to Cosmo doesn't exist.
  class ConfigNotFoundError < Error
    def initialize(config_file)
      super("No such file #{config_file}")
    end
  end

  # A delayed job or a cron while scheduling is turned off.
  class SchedulingDisabledError < Error
    def initialize
      super("Scheduling is turned off (config.scheduled.enabled = false), so delayed jobs and crons are unavailable")
    end
  end

  # A job was published to a stream that doesn't exist.
  class StreamNotFoundError < Error
    def initialize(stream_name)
      super("Missing stream `#{stream_name}`")
    end
  end

  # Some jobs of a +perform_bulk+ were not enqueued.
  class BulkEnqueueError < Error
    # @return [Array<String, nil>] each job's jid, nil for one that was not enqueued
    attr_reader :jids
    # @return [Hash{Integer => StandardError}] why each failed job was not enqueued, by its index
    attr_reader :errors

    # Keeps the jids and the errors by index, so a caller can tell which jobs went out, and names the first error in
    # the message.
    #
    # @param jids [Array<String, nil>]
    # @param errors [Hash{Integer => StandardError}]
    def initialize(jids, errors)
      @jids = jids
      @errors = errors
      super("#{errors.size} of #{jids.size} jobs were not enqueued: #{errors.values.first.message}")
    end
  end

  # A worker can't load the class of the job it received.
  class JobClassNotFoundError < Error
    def initialize(class_name)
      super("#{class_name} class not found")
    end
  end

  # A job was still running when the worker's shutdown timed out.
  class JobInterruptedError < Error
    def initialize
      super("Job was still running when the worker shutdown timed out")
    end
  end

  # A {Continuable} job's steps don't match: a step is repeated or nested, or a resumed job doesn't meet the step it
  # stopped in.
  class InvalidStepError < Error; end

  # A {Continuable} job resumed more often than its +resumptions:+ allow.
  class ResumeLimitError < Error
    def initialize(limit)
      super("Job was resumed #{limit} times, its resumptions limit")
    end
  end

  # A job ran longer than its +limit: { duration: }+.
  class JobTimeoutError < Error
    def initialize(seconds)
      super("Job exceeded its #{seconds}s duration limit")
    end
  end

  # A worker was told to pull from a job stream that isn't configured.
  class UnknownJobStreamError < Error
    def initialize(names, configured)
      super("Unknown job stream#{"s" if names.size > 1} #{names.map { "`#{_1}`" }.join(", ")}; " \
            "configured: #{configured.empty? ? "none" : configured.map { "`#{_1}`" }.join(", ")}")
    end
  end
end

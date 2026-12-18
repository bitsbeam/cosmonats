# frozen_string_literal: true

require "cosmo/api/kv"
require "cosmo/api/counter"
require "cosmo/api/registry"
require "cosmo/api/stream"
require "cosmo/api/stats"
require "cosmo/api/cron"
require "cosmo/api/batch"
require "cosmo/api/waits"

module Cosmo
  # Read and change what Cosmo keeps in NATS: streams, jobs, batches, crons, KV buckets and the dashboard stats.
  module API
  end
end

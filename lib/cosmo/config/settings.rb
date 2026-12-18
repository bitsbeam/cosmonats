# frozen_string_literal: true

module Cosmo
  class Config < ::Hash
    # +config.services+ in Cosmo.configure: +num_replicas+ for Cosmo's own streams and KV buckets, e.g. 3 on a NATS
    # cluster. Streams in cosmo.yml set their own +num_replicas+.
    Services = Struct.new(:num_replicas, keyword_init: true)

    # +config.scheduled+ in Cosmo.configure. Turned off, Cosmo neither creates the scheduled stream nor runs the
    # scheduler, and delayed jobs (+perform_in+/+perform_at+) and crons raise {SchedulingDisabledError}.
    Scheduled = Struct.new(:enabled, keyword_init: true)

    # +config.dead+ in Cosmo.configure: the dead-letter stream's retention (+max_age+ in seconds or a duration such as
    # "7d"). Turned off, a job that gives up is dropped instead of parked.
    Dead = Struct.new(:enabled, :max_age, :max_msgs, :max_bytes, keyword_init: true)

    # +config.batches+ in Cosmo.configure: how long a batch's tracking data lives (seconds or a duration such as "3d").
    Batches = Struct.new(:expiry, keyword_init: true)

    # +config.waits+ in Cosmo.configure: limits for {Continuable} jobs that wait (seconds or a duration such as "30d").
    # +max_wait+ is how long an +await+ without a +timeout:+ waits before it returns +:timeout+. +signal_ttl+ is how
    # long a sent signal is kept for an +await+ that hasn't read it. +nil+ turns either limit off.
    Waits = Struct.new(:max_wait, :signal_ttl, keyword_init: true)

    # +config.metrics+ in Cosmo.configure: per-day job metrics behind the web UI's Metrics tab, kept for +retention+
    # (seconds or a duration such as "30d"). Turned off, nothing is recorded and the tab is hidden.
    Metrics = Struct.new(:enabled, :retention, keyword_init: true)

    # +config.web+ in Cosmo.configure: settings for the monitoring UI ({Cosmo::Web}). +jid_link+ turns every job ID
    # into a link, e.g. to the job's logs in Grafana: a URL template whose +%{jid}+, +%{class}+ and +%{stream}+ are
    # filled in URL-escaped, or a callable given the job's payload Hash (+:jid+, +:class+, +:args+, ...) that returns
    # the URL, or +nil+ for plain text. Only http(s) URLs are linked. +bid_link+ does the same for batch IDs, with
    # +%{bid}+ and +%{parent_id}+ in a template, or a callable given +:bid+, +:parent_id+ and +:description+.
    WebUI = Struct.new(:jid_link, :bid_link, keyword_init: true)
  end
end

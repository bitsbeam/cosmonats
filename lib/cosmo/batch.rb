# frozen_string_literal: true

require "securerandom"
require "cosmo/batch/callback"
require "cosmo/batch/dispatcher"
require "cosmo/batch/counters"

module Cosmo
  # Groups jobs together and runs a callback once they've all finished.
  #
  #   batch = Cosmo::Batch.new
  #   batch.jobs { MyJob.perform_async(1); MyJob.perform_async(2) }
  #   batch.on(:complete, MyCallback, user_id: 1)
  #
  # :complete fires once every job is done, pass or fail.
  # :success only fires if none of them ended up dead-lettered or dropped.
  #
  # The callback is a plain Ruby class, not a job. It just needs an
  # on_complete/on_success(status, options) method:
  #
  #   class MyCallback
  #     def on_complete(status, options)
  #       Notifier.notify(options[:user_id], "#{status[:succeeded]}/#{status[:total]} done")
  #     end
  #   end
  #
  # It still runs on the worker pool, not on the thread that finished the
  # batch - it's wrapped in an internal Batch::Callback job.
  #
  #   status - { bid:, total:, succeeded:, failed: }
  #   options - arbitrary custom arguments passed to #on
  #
  # Only jobs enqueued inside a #jobs block count. Nested batches must be created explicitly,
  # by passing the parent's batch_id:
  #
  #   Cosmo::Batch.new(parent: batch_id)
  #
  # A nested batch counts as one job of its parent. If anything fails in it,
  # the failure is propagated to the parent counter either. The parent succeeds
  # when everything succeeds. Always call #jobs at least once, even with nothing
  # in it - a batch that never gets a #jobs call never closes and never fires.
  #
  # A nested batch's id is a path: its parent's id, a dot, and its own id, so +Batch.new(bid: "rows", parent: "import")+
  # is +import.rows+, and +Batch.new(bid: "import.rows")+ is the same batch. Creating a nested batch again, as a retried
  # job does, links it to its parent only once.
  #
  # You can pass your own bid instead of letting one be generated - useful
  # when something else (e.g. an ActiveRecord id) needs to match it:
  #
  #   Cosmo::Batch.new(bid: your_id)
  #
  # Same meaning as a plain #new either way - it's still a fresh batch.
  #
  # A description is shown on the batch's card and table row in the web UI. It may hold a little HTML
  # (links, bold, code), anything else is escaped:
  #
  #   Cosmo::Batch.new(description: 'Import <a href="https://example.com/imports/1">#1</a>')
  #
  # == How this is actually stored in NATS
  #
  # Every batch has an id (bid, a random hex string). State lives
  # in two places, both keyed by that bid:
  #
  # 1. Three atomic counters (via Batch::Counters, namespace "batch", in the
  #    _cosmobatches stream, which expires them with the KV state below):
  #
  #      <bid>.total    - how many jobs have ever joined this batch
  #      <bid>.pending  - how many of them are still running
  #      <bid>.failed   - how many ended up dead-lettered or dropped
  #
  #    Each increment/decrement is one atomic NATS publish, and the reply
  #    tells you the resulting value right away - no separate read needed.
  #    Whichever decrement of +pending+ happens to bring it down to exactly
  #    0 is the one that finalizes the batch (see #release_pending). Since
  #    it's a single atomic counter, exactly one decrement can ever be "the
  #    one that hits zero", so the batch can't finish twice or too early.
  #
  # 2. A KV bucket (BUCKET, ttl'd so old batches clean themselves up):
  #
  #      <bid>.meta               - { created_at, description, workflow }, written once at creation
  #      <bid>.callback.success   - { class, opts } from #on(:success, ...)
  #      <bid>.callback.complete  - { class, opts } from #on(:complete, ...)
  #      <bid>.ready              - { total, succeeded, failed }, written once
  #                                  by #finalize, right after reading the counters
  #      <bid>.fired.success      - exists once the :success callback has run
  #      <bid>.fired.complete     - exists once the :complete callback has run
  #      <bid>.finalized          - exists once #finalize has run for this bid
  #
  #    A nested batch's keys sit under its parent's, as its bid is a path: +*.meta+ matches the batches without a
  #    parent, +<bid>.*.meta+ a batch's children. Its meta is written once, with kv.create, after the parent's
  #    counters, so it also marks the batch as linked.
  #
  #    The fired.* and finalized keys are write-once: kv.create raises if the
  #    key already exists. That's what stops the same callback (or the same
  #    finalize) from running twice when two things race to trigger it - a
  #    job finishing at the same moment someone calls #on, for example.
  class Batch
    extend Dispatcher

    # The KV bucket of batch state: meta, callbacks and markers.
    BUCKET = "_cosmobatches"
    # The events a callback can be registered for.
    EVENTS = %i[success complete].freeze

    # The batch whose {#jobs} block is running on this thread; jobs enqueued now join it.
    #
    # @return [Batch, nil] the batch whose #jobs block runs on this thread
    def self.current
      Thread.current[:cosmo_batch]
    end

    # Called by Job::Processor when a job is done for good - acked, or
    # dead-lettered/dropped. Never call this for a retry. JID is used to dedupe: if the same
    # job's ack gets lost, and it's redelivered, we don't want to count it twice.
    #
    # @param bid [String]
    # @param jid [String]
    # @param success [Boolean] false when the job was dead-lettered or dropped
    # @return [void]
    def self.notify(bid, jid, success:)
      counter.increment!("#{bid}.failed", msg_id: "batch.#{bid}.#{jid}.failed") unless success
      release_pending(bid, msg_id: "batch.#{bid}.#{jid}.pending")
    end

    # The total, pending and failed counters of every batch, shared by all batches.
    #
    # @return [Counters]
    def self.counter
      @counter ||= Counters.new("batch")
    end

    # The batch state bucket, whose entries expire after +config.batches.expiry+.
    #
    # @return [API::KV] the bucket holding every batch's metadata, callbacks, and results
    def self.kv
      @kv ||= API::KV.new(BUCKET, ttl: Utils::Duration.parse(Config.batches.expiry), replicas: Config.services.num_replicas)
    end

    # A handle to a batch that exists, writing nothing, unlike {#initialize}.
    #
    # @param bid [String] the batch's full id
    # @return [Batch]
    def self.find(bid)
      allocate.tap do |batch|
        batch.instance_variable_set(:@bid, bid)
        batch.instance_variable_set(:@parent_id, Batch.parent(bid))
      end
    end

    # Reads the parent's id off a nested batch's id, which is a dotted path, with no lookup.
    #
    # @param bid [String] a batch id
    # @return [String, nil] the parent's id taken from a nested batch's path, nil for a batch without a parent
    def self.parent(bid)
      bid.include?(".") ? bid[0...bid.rindex(".")] : nil
    end

    attr_reader :bid, :parent_id, :description

    # Creates a batch and writes its meta: a nested one is linked under its parent, so the parent waits for it.
    #
    # @param bid [String, nil] your own batch id instead of a generated one; with +parent:+ the batch's own part,
    #   without it a full id, where a path names a nested batch
    # @param parent [String, nil] the enclosing batch's id
    # @param description [String, nil] free text, optionally with links, shown in the web UI
    # @param workflow [Array<Hash>, nil] the nodes of a {Workflow} or {Chain} run, each its +name+, +after+ and +jobs+
    # @raise [Cosmo::ArgumentError] when +bid+ holds a dot while +parent:+ is given
    def initialize(bid: nil, parent: nil, description: nil, workflow: nil)
      raise ArgumentError, "batch id #{bid} can't hold a dot when parent: is given" if parent && bid&.include?(".")

      @bid = parent ? "#{parent}.#{bid || SecureRandom.hex(8)}" : bid || SecureRandom.hex(8)
      @parent_id = Batch.parent(@bid)
      @description = description
      meta = Utils::Json.dump({ created_at: Time.now.to_i, description:, workflow: }.compact)
      @parent_id ? link(meta) : kv.set("#{@bid}.meta", meta)
    end

    # Every perform_async/perform_at/perform_in called inside this block
    # joins the batch. Holds a placeholder "pending" slot for the whole
    # block, so the batch can't finish while you're still adding jobs, even
    # if the first one completes instantly. The placeholder never counts
    # toward total, so it doesn't skew the stats. Safe to call more than
    # once. If the block raises, we still release the placeholder (so the
    # batch isn't stuck) and let the error propagate as normal.
    #
    # Pass +retriable: true+ when the block can run again for the same batch, such as in a
    # job that is retried after its worker died. The placeholder is then opened and
    # released only once, however many times the block runs, and it is kept when the
    # block raises, so the run that retries it is the one to release it. The block
    # itself still runs every time: publish its jobs with fixed jids so a rerun does not
    # duplicate them. Only one retriable block per batch is supported.
    #
    #   batch.jobs(retriable: true) { rows.each { RowJob.set(jid: ...).perform_async(_1) } }
    #
    # @param retriable [Boolean] whether the block may run more than once
    # @yieldreturn [Object]
    # @return [Object] the block's result
    def jobs(retriable: false)
      previous = Thread.current[:cosmo_batch]
      retriable ? open_once : counter.increment!("#{bid}.pending")
      Thread.current[:cosmo_batch] = self
      finished = false
      begin
        result = yield
        finished = true
        result
      ensure
        Thread.current[:cosmo_batch] = previous
        if !retriable
          release_pending
        elsif finished
          close_once
        end
      end
    end

    # Holds the batch open across jobs, the way #jobs does for its block: the batch can't finish until #release,
    # however many times either is called. Don't combine it with a +jobs(retriable: true)+ block on the same batch.
    #
    # @return [void]
    def hold = open_once

    # Releases the slot #hold took, letting the batch finish once nothing else is pending.
    #
    # @return [void]
    def release = close_once

    # Registers a callback for +event+ (:success or :complete). Can be
    # called before or after #jobs - if the batch already finished, it
    # fires right away.
    #
    # @param event [Symbol] +:success+ or +:complete+
    # @param klass [Class] a class whose instances respond to +on_success+/+on_complete+ with +(status, options)+
    # @param opts [Hash] passed to the callback as +options+
    # @return [void]
    # @raise [ArgumentError] for any other event
    def on(event, klass, **opts)
      raise ArgumentError, "event must be :success or :complete" unless EVENTS.include?(event)

      kv.set("#{bid}.callback.#{event}", Utils::Json.dump({ class: klass.name, opts: opts }))
      try_fire(event)
    end

    # Called by Job#perform for each job added inside #jobs, and once per chunk by perform_bulk.
    # @param count [Integer] how many jobs join the batch
    # @return [void]
    def register_job!(count = 1)
      counter.increment!("#{bid}.total", by: count)
      counter.increment!("#{bid}.pending", by: count)
    end

    # Undoes #register_job! when the publish itself failed, so the job
    # never really joined the batch. Unlike a real completion, this also
    # reverts total, not just pending.
    # @param count [Integer] how many registered jobs were not published
    # @return [void]
    def rollback_job!(count = 1)
      return unless count.positive?

      counter.decrement!("#{bid}.total", by: count)
      release_pending(count)
    end

    private

    # The counter publish carries a fixed Nats-Msg-Id, which JetStream only remembers for the counters stream's
    # duplicate_window, so a KV marker written after it makes a later run skip the step for good.
    def open_once
      return if kv.get(once_key(:open))

      counter.increment!("#{bid}.pending", msg_id: "batch.#{bid}.open")
      mark_once(:open)
    end

    def close_once
      return if kv.get(once_key(:close))

      release_pending(msg_id: "batch.#{bid}.close")
      mark_once(:close)
    end

    def once_key(step) = "#{bid}.retriable.#{step}"

    def mark_once(step)
      kv.create(once_key(step), "1")
    rescue NATS::KeyValue::KeyWrongLastSequenceError
      nil
    end

    # Bridges instance methods to the private class methods Dispatcher adds to Batch
    def counter = self.class.counter
    def kv = self.class.kv
    def link(meta) = self.class.send(:link, bid, parent_id, meta)
    def release_pending(count = 1, msg_id: nil) = self.class.send(:release_pending, bid, by: count, msg_id:)
    def try_fire(event) = self.class.send(:try_fire, bid, event)
  end
end

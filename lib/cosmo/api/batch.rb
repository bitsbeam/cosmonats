# frozen_string_literal: true

module Cosmo
  module API
    # Read-model over Cosmo::Batch's KV/counter state, for the status API and Web UI.
    class Batch
      # Batches per page.
      LIMIT = 25
      # The KV keys of top-level batches.
      META = "*.meta"

      # A slice of batches, newest first, with the cursors that lead to its neighbours (nil when there is none).
      Page = Struct.new(:batches, :newer, :older)

      # A node of a {Cosmo::Workflow} run, or a link of a {Cosmo::Chain} run: its name, the nodes it runs after, its
      # batch once the node started, and its state, one of +:done+, +:failed+, +:running+, +:waiting+ (not started
      # yet) and +:skipped+ (never run, as a node it runs after failed or was skipped, or the run is over).
      Node = Struct.new(:name, :after, :state, :batch)

      # What was read of finished batches, kept per Ruby process: a finished batch no longer changes, so the web UI's
      # refreshes read it once. Holds up to +limit+ batches, dropping the oldest first.
      class Finished
        # Starts an empty store that holds up to +limit+ batches.
        #
        # @param limit [Integer] the most batches kept
        def initialize(limit)
          @limit = limit
          @lock = Mutex.new
          @entries = {}
        end

        # Answers +key+ for +bid+ from the store, or runs the block and keeps its value when the block marks it final.
        #
        # @param bid [String]
        # @param key [Symbol] what was read of the batch
        # @yieldreturn [Array(Object, Boolean)] the value, and whether it is final and can be kept
        # @return [Object] the kept value, or the block's
        def remember(bid, key)
          entry = @lock.synchronize { @entries[bid] }
          return entry[key] if entry&.key?(key)

          value, final = yield
          store(bid, key, value) if final
          value
        end

        # Counts the batches held, which never goes past the limit given to {#initialize}.
        #
        # @return [Integer] how many batches are kept
        def size
          @lock.synchronize { @entries.size }
        end

        private

        def store(bid, key, value)
          @lock.synchronize do
            @entries.shift if @entries.size >= @limit && !@entries.key?(bid)
            (@entries[bid] ||= {})[key] = value
          end
        end
      end

      # The most finished batches {.finished} keeps.
      FINISHED_LIMIT = 10_000

      # One page of the batches without a parent, or of the batches nested right in +parent+, newest first: a nested
      # batch's meta key holds a dot more, so +*.meta+ leaves it out, and +<parent>.*.meta+ leaves out deeper ones.
      # Batch ids are random, so key order says nothing about age; the bucket keeps writes in creation order, so pages
      # are cursors over its sequences (see {KV#direct_before}) and only a page's metas are read.
      #
      # @param before [Integer, nil] the +older+ cursor of the page above: show the batches written before it
      # @param after [Integer, nil] the +newer+ cursor of the page below: show the batches written after it
      # @param limit [Integer] batches per page
      # @param parent [String, nil] list this batch's children instead of the batches without a parent
      # @return [Page]
      def self.page(before: nil, after: nil, limit: LIMIT, parent: nil)
        subject = parent ? "#{parent}.#{META}" : META
        entries = after ? kv.direct_after(subject, after:, limit:) : kv.direct_before(subject, before:, limit:)
        return Page.new([], nil, nil) if entries.empty?

        newest = entries.first.last
        oldest = entries.last.last
        batches = entries.map { |key, value, _| new(key.delete_suffix(".meta"), value) }
        Page.new(batches, (newest if newer?(newest, subject)), (oldest if older?(oldest, subject)))
      end

      # Tells whether a page has a newer page before it, so the web UI knows to link to it.
      #
      # @param newest [Integer] the sequence of a page's newest batch
      # @param subject [String] the metas the page lists
      # @return [Boolean] whether a batch was created after it
      def self.newer?(newest, subject = META)
        kv.direct_count(subject, since: newest + 1).positive?
      end

      # Tells whether a page has an older page after it, so the web UI knows to link to it.
      #
      # @param oldest [Integer] the sequence of a page's oldest batch
      # @param subject [String] the metas the page lists
      # @return [Boolean] whether a batch was created before it
      def self.older?(oldest, subject = META)
        kv.direct_count(subject) > kv.direct_count(subject, since: oldest)
      end

      # The batches a page's breadcrumb leads through: every batch the path of +bid+ names, outermost first.
      #
      # @param bid [String]
      # @return [Array<String>] the ids, ending with +bid+
      def self.path(bid)
        parts = bid.split(".")
        parts.each_index.map { |i| parts[0..i].join(".") }
      end

      # Counts the batches without a parent by direct gets, reading no further than +limit+.
      #
      # @param limit [Integer] the most batches to count
      # @return [Integer]
      def self.count(limit:)
        kv.direct_entries("*.meta", limit:).size
      end

      # The bucket {Cosmo::Batch} keeps its state in, read here and never written.
      #
      # @return [KV] the bucket holding each batch's meta, callbacks and finalized snapshot
      def self.kv
        Cosmo::Batch.kv
      end

      # The counters {Cosmo::Batch} updates as its jobs finish, read for an open batch's live stats.
      #
      # @return [Cosmo::Batch::Counters] the per-batch total, pending and failed counters
      def self.counter
        Cosmo::Batch.counter
      end

      # The process-wide store of finished batches, created on first use.
      #
      # @return [Finished] what was read of finished batches, shared by every reader in this Ruby process
      def self.finished
        @finished ||= Finished.new(FINISHED_LIMIT)
      end

      attr_reader :bid

      # Wraps batch +bid+ for reading; nothing is fetched until a reader asks.
      #
      # @param bid [String] the batch id
      # @param meta [String, nil] the batch's stored meta when already read, so it isn't read again
      def initialize(bid, meta = nil)
        @bid = bid
        @meta = Utils::Json.parse(meta) if meta
      end

      # Reads the batch's meta (+created_at+, +description+, +workflow+) once and keeps it.
      #
      # @return [Hash] the batch's stored metadata, empty when it has none
      def meta
        @meta ||= Utils::Json.parse(kv.get("#{bid}.meta")&.value) || {}
      end

      # Finds the enclosing batch from the id alone, with no lookup.
      #
      # @return [String, nil] the enclosing batch's id for a nested batch, taken from its path
      def parent_id
        Cosmo::Batch.parent(bid)
      end

      # The short name the web UI shows for the batch instead of its full path.
      #
      # @return [String] the batch's own id: the last part of a nested batch's path
      def name
        bid.split(".").last
      end

      # The batches nested in this one, oldest first.
      #
      # @param limit [Integer] the most children to read
      # @return [Array<Batch>]
      def children(limit: LIMIT)
        kv.direct_entries("#{bid}.*.meta", limit:).map { |key, value| self.class.new(key.delete_suffix(".meta"), value) }
      end

      # Counts the child batches on the server; once the batch has finished, the count is kept.
      #
      # @return [Integer] how many batches are nested in this one, counted without reading them
      def nested_count
        lasting(:nested_count) { kv.direct_count("#{bid}.*.meta") }
      end

      # The nodes of a {Cosmo::Workflow} run, or the links of a {Cosmo::Chain} run, in the order the run added them.
      #
      # @return [Array<Node>, nil] nil for a batch that isn't a run
      def workflow
        recorded = meta[:workflow]
        return unless recorded

        lasting(:workflow) { nodes(recorded) }
      end

      # The text the batch was created with, which tells batches apart in the web UI.
      #
      # @return [String, nil] the description given to +Cosmo::Batch.new+
      def description
        meta[:description]
      end

      # When the batch was created, in Unix seconds, from its meta.
      #
      # @return [Integer, nil]
      def created_at
        meta[:created_at]
      end

      # When the batch finished, read from the snapshot written once it was finalized.
      #
      # @return [Integer, nil] Unix seconds when the batch finished, nil while open or for a batch finished before it was recorded
      def finished_at
        snapshot&.dig(:finished_at)
      end

      # How long the batch took; nil while it is open or when either time is missing.
      #
      # @return [Integer, nil] seconds from creation to finish
      def duration
        finished = finished_at
        created = created_at
        finished - created if finished && created
      end

      # Whether the batch has been finalized.
      #
      # @return [Boolean]
      def ready?
        !snapshot.nil?
      end

      # { total:, pending:, succeeded:, failed: } -- read from the +ready+
      # snapshot once finalized (counters are reset by then), or live off the
      # counters (with +pending+ still moving) while the batch is still open.
      #
      # @return [Hash]
      def stats
        snapshot ? snapshot.merge(pending: 0) : live_stats
      end

      # Reads the job class and options set with +Cosmo::Batch#on+ to run when +event+ fires.
      #
      # @param event [Symbol] +:success+ or +:complete+
      # @return [Hash, nil] the callback registered for +event+
      def callback(event)
        entry = kv.get("#{bid}.callback.#{event}")
        Utils::Json.parse(entry&.value)
      end

      # Reads both callbacks, for the batch's page.
      #
      # @return [Hash{Symbol => Hash, nil}] the +:success+ and +:complete+ callbacks
      def callbacks
        { success: callback(:success), complete: callback(:complete) }
      end

      # Tells whether +event+'s callback has run, from the write-once marker the batch sets when it fires.
      #
      # @param event [Symbol] +:success+ or +:complete+
      # @return [Boolean] whether the callback for +event+ has already fired
      def fired?(event)
        !!kv.get("#{bid}.fired.#{event}")
      end

      private

      def snapshot
        @snapshot ||= self.class.finished.remember(bid, :snapshot) do
          value = Utils::Json.parse(kv.get("#{bid}.ready")&.value)
          [value, !value.nil?]
        end
      end

      def lasting(key)
        self.class.finished.remember(bid, key) do
          final = ready?
          [yield, final]
        end
      end

      def nodes(recorded)
        started = children(limit: recorded.size).to_h { |b| [b.name, b] }
        states = Cosmo::Workflow.states(recorded) { |name| started[name]&.then { |b| node_state(b) } }
        over = ready?
        recorded.map do |n|
          state = over && states[n[:name]] == :waiting ? :skipped : states[n[:name]]
          Node.new(n[:name], n[:after], state, started[n[:name]])
        end
      end

      def node_state(batch)
        return :running unless batch.ready?

        batch.stats[:failed].to_i.positive? ? :failed : :done
      end

      # The slot a retriable block or Batch#hold keeps open is pending without being a job, so it isn't counted.
      def live_stats
        total = counter.get("#{bid}.total")
        failed = counter.get("#{bid}.failed")
        pending = [counter.get("#{bid}.pending") - (held? ? 1 : 0), 0].max
        { total: total, pending: pending, succeeded: [total - failed - pending, 0].max, failed: failed }
      end

      def held?
        !!kv.get("#{bid}.retriable.open") && !kv.get("#{bid}.retriable.close")
      end

      def kv
        self.class.kv
      end

      def counter
        self.class.counter
      end
    end
  end
end

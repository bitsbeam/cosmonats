# frozen_string_literal: true

module Cosmo
  module API
    # The {Continuable} jobs that wait, and the signals sent to them, in the +_cosmowaits+ KV bucket:
    #
    #   job.<jid>              - the waiting job: its class, arguments, options, progress and what it waits for
    #   signal.<jid>.<name>    - a signal's data, until the +await+ that receives it finishes its step
    class Waits
      # The KV bucket of waiting jobs and signals.
      BUCKET = "_cosmowaits"

      # Waiting jobs per page.
      LIMIT = 25

      # The shared instance, so every caller reads and writes the same +_cosmowaits+ bucket.
      #
      # @return [Waits]
      def self.instance
        @instance ||= new
      end

      def initialize
        @kv = KV.new(BUCKET, { replicas: Config.services.num_replicas, allow_msg_ttl: true })
      end

      # Stores a waiting job under +job.<jid>+, with everything needed to publish it again when it wakes.
      #
      # @param jid [String]
      # @param record [Hash] what {Continuable.wake} needs to publish the job again
      # @return [void]
      def park(jid, record)
        @kv.set("job.#{jid}", Utils::Json.dump(record))
      end

      # Reads a waiting job's record. The revision lets a waker claim it with {#claim}, so only one waker wins.
      #
      # @param jid [String]
      # @return [Array(Hash, Integer), nil] the waiting job's record and its revision, nil when it doesn't wait
      def find(jid)
        entry = @kv.get("job.#{jid}")
        record = entry&.value && Utils::Json.parse(entry.value)
        [record, entry.revision] if record
      end

      # Replaces a waiting job's record, only if nothing changed it since +revision+.
      #
      # @param jid [String]
      # @param record [Hash]
      # @param revision [Integer]
      # @return [Boolean] whether it was replaced
      def claim(jid, record, revision)
        @kv.kv.update("job.#{jid}", Utils::Json.dump(record), last: revision)
        true
      rescue NATS::KeyValue::KeyWrongLastSequenceError
        false
      end

      # Removes a waiting job's record without a trace, so {#count} stays exact.
      #
      # @param jid [String]
      # @return [void]
      def remove(jid)
        @kv.erase("job.#{jid}")
      end

      # Counts the waiting jobs. NATS does the counting, so no record is read.
      #
      # @return [Integer] how many jobs wait, counted by the server
      def count
        @kv.direct_count("job.>")
      end

      # A page of the waiting jobs, in the order of their jids.
      #
      # @param page [Integer] from 1
      # @param limit [Integer]
      # @return [Array<Hash>] each job's record (+class+, +args+, +options+, +continuation+, +wait+, +parked_at+), with
      #   its +jid+
      def page(page: 1, limit: LIMIT)
        keys = @kv.direct_keys("job.>").sort.slice((page - 1) * limit, limit) || []
        values = @kv.direct_values(keys)
        keys.filter_map { |k| values[k] && Utils::Json.parse(values[k])&.merge(jid: k.delete_prefix("job.")) }
      end

      # Publishes a waiting job again now, as if what it waits for had come. A job waiting for a signal resumes
      # without it, so its +await+ waits again.
      #
      # @param jid [String]
      # @return [Boolean] whether the job was waiting and is now resumed
      def resume(jid)
        record, = find(jid)
        record ? Continuable.wake(jid, record.dig(:wait, :token), "manual") : false
      end

      # Sends the signal a waiting job awaits, with no data.
      #
      # @param jid [String]
      # @return [Boolean] whether the job was waiting for a signal and is now resumed
      def signal!(jid)
        record, = find(jid)
        name = record&.dig(:wait, :signal)
        name ? Continuable.signal(jid, name) : false
      end

      # Drops a waiting job, so it never runs again, with the signals sent to it. Its batch counts it as failed.
      #
      # @param jid [String]
      # @return [Boolean] whether the job was waiting and is now dropped
      def cancel(jid) # rubocop:disable Naming/PredicateMethod
        record, revision = find(jid)
        return false unless record && Continuable.claimed?(jid, record, revision, "cancel")

        remove(jid)
        Continuable.drop_timer(jid, record[:wait])
        @kv.erase("signal.#{jid}.>")
        batch_id = record.dig(:options, :batch_id)
        Cosmo::Batch.notify(batch_id, jid, success: false) if batch_id
        true
      end

      # Stores a signal under +signal.<jid>.<name>+, replacing an earlier one of the same name. It stays until the
      # step that received it finishes (see {#consume}), or until +config.waits.signal_ttl+ ends, so a signal no
      # job reads doesn't stay forever.
      #
      # @param jid [String]
      # @param name [String]
      # @param data [Hash]
      # @return [void]
      def signal(jid, name, data)
        key = "signal.#{jid}.#{name}"
        value = Utils::Json.dump(data)
        ttl = Config.waits.signal_ttl
        return @kv.set(key, value) unless ttl

        @kv.put(key, value, ttl: Utils::Duration.parse(ttl))
      end

      # Reads a stored signal's data.
      #
      # @param jid [String]
      # @param name [String]
      # @return [Hash, nil] the signal's data, nil when it wasn't sent
      def signal_data(jid, name)
        entry = @kv.get("signal.#{jid}.#{name}")
        entry&.value && Utils::Json.parse(entry.value)
      end

      # Deletes signals the job has used, once its message is settled past the step that received them.
      #
      # @param jid [String]
      # @param names [Array<String>]
      # @return [void]
      def consume(jid, names)
        names.each { |n| @kv.erase("signal.#{jid}.#{n}") }
      end
    end
  end
end

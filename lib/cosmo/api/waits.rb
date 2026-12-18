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

      # @return [Waits]
      def self.instance
        @instance ||= new
      end

      def initialize
        @kv = KV.new(BUCKET, { replicas: Config.services.num_replicas })
      end

      # @param jid [String]
      # @param record [Hash] what {Continuable.wake} needs to publish the job again
      # @return [void]
      def park(jid, record)
        @kv.set("job.#{jid}", Utils::Json.dump(record))
      end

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

      # @param jid [String]
      # @return [void]
      def remove(jid)
        @kv.delete("job.#{jid}")
      end

      # @param jid [String]
      # @param name [String]
      # @param data [Hash]
      # @return [void]
      def signal(jid, name, data)
        @kv.set("signal.#{jid}.#{name}", Utils::Json.dump(data))
      end

      # @param jid [String]
      # @param name [String]
      # @return [Hash, nil] the signal's data, nil when it wasn't sent
      def signal_data(jid, name)
        entry = @kv.get("signal.#{jid}.#{name}")
        entry&.value && Utils::Json.parse(entry.value)
      end

      # @param jid [String]
      # @param names [Array<String>]
      # @return [void]
      def consume(jid, names)
        names.each { |n| @kv.delete("signal.#{jid}.#{n}") }
      end
    end
  end
end

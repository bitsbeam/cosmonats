# frozen_string_literal: true

require "cosmo/api/job"

module Cosmo
  module API
    # A NATS stream, with what the web UI does to it: page through its jobs, retry, delete, purge and pause.
    class Stream
      # Jobs per page.
      LIMIT = 20

      include Enumerable

      # Lists every stream NATS holds, internal ones included, with one listing request.
      #
      # @return [Array<Stream>] every stream, each answering #info from this one listing
      def self.all
        client.list_streams.map { new(_1.config.name, _1) }
      end

      # Lists the streams Cosmo set up for jobs (metadata +_cosmo.type+ is +jobs+), leaving out +scheduled+ and
      # +dead+.
      #
      # @return [Array<Stream>] the job streams, each answering #info from this one listing
      def self.jobs
        client.list_streams.select { _1.config.metadata&.[](:"_cosmo.type") == "jobs" }
              .reject { %w[scheduled dead].include?(_1.config.name) }
              .map { new(_1.config.name, _1) }
      end

      # The shared NATS client every stream reads through.
      #
      # @return [Client]
      def self.client
        @client ||= Client.instance
      end

      attr_reader :name

      # Wraps the stream named +name+; nothing is read from NATS until a method needs it.
      #
      # @param name [String]
      # @param info [NATS::JetStream::API::StreamInfo, nil] the stream's info from a listing, kept instead of fetched
      def initialize(name, info = nil)
        @name = name
        @info = info
      end

      # Reads the stream's state (message counts, sequences) and config (subjects, metadata).
      #
      # @return [Hash] the stream's +:state+ and +:config+ as JetStream reports them, from the listing the stream
      #   came from or else fetched fresh on every call
      def info
        info = @info || client.stream_info(name)
        { state: info.state, config: info.config }
      end

      # Counts the jobs in the stream; the +scheduled+ stream also holds cron templates, which are left out.
      #
      # @return [Integer] the stream's messages, not counting cron schedule templates; 0 when NATS can't be read
      def total
        state, config = info.values_at(:state, :config)
        messages = state.messages.to_i
        return messages unless Array(config.subjects).any? { _1.start_with?(Cron::Entry::SUBJECT_PREFIX) }

        cron_count = client.cron_subjects_in_stream(name, "#{Cron::Entry::SUBJECT_PREFIX}.>").size
        [messages - cron_count, 0].max
      rescue NATS::Error
        0
      end
      alias size total

      # Counts the redelivered messages the stream's consumers report, which is how the web UI counts a stream's
      # retries.
      #
      # @return [Integer] redeliveries across the stream's consumers
      def retries
        consumers.sum { _1["num_redelivered"].to_i }
      end

      # Lists the stream's consumers for its page in the web UI; an empty list when NATS can't be read.
      #
      # @return [Array<Hash>] the stream's consumers as JetStream reports them, with their config and delivery state
      def consumers
        client.list_consumers(name)
      rescue NATS::Error
        []
      end

      # Walks the stream's job messages in sequence order, from {#offset} or the first message.
      #
      # @yieldparam job [Job]
      # @return [void]
      def each
        return if total.zero?

        candidates = {}
        current, last, subjects = scan_range

        loop do
          break if current > last

          subject, job = next_candidate(subjects, candidates, current)
          break unless job

          candidates.delete(subject)
          current = job.seq.to_i + 1

          yield job
        end
      end

      # Sets the sequence {#each} starts at.
      #
      # @param value [Integer]
      # @return [self]
      def offset(value)
        @offset = value.to_i
        self
      end

      # Reads one page of the stream's jobs, by page number or by a cursor after the last job seen.
      #
      # @param page [Integer, nil] 1-based page, counted in sequences from the first message (or the last, for +:desc+)
      #   where +:desc+ counts messages, so deleted ones leave no gaps
      # @param limit [Integer, nil] jobs per page, {LIMIT} when nil
      # @param order [Symbol] +:asc+ for oldest first, +:desc+ for newest first
      # @param after [Integer, nil] a cursor: the sequence of the last job already seen, read oldest first and costing
      #   one lookup per job however sparse the stream is; +page+ is ignored when it is given
      # @return [Array<Job>]
      def messages(page: nil, limit: nil, order: :asc, after: nil)
        limit = (limit || LIMIT).to_i
        return offset(after.to_i + 1).first(limit) if after

        page = [page.to_i, 1].max
        order == :desc ? messages_desc(page, limit) : messages_asc(page, limit)
      end

      # Counts the messages from +seq+ on, which places a sequence in the stream without reading a message.
      #
      # @param seq [Integer]
      # @return [Integer] how many messages sit at or after +seq+, counted by the server however sparse the stream is
      def pending_from(seq)
        client.count_messages(name, ">", since: seq)
      end

      # Tells which page a cursor-based read is on: the Jobs page divides this by the page size.
      #
      # @param after [Integer] a cursor, the sequence of the last message already seen
      # @param total [Integer] the stream's messages, when already known
      # @return [Integer] how many messages sit at or below the cursor, so a page's place in the stream
      def skipped(after, total: self.total)
        [total - pending_from(after + 1), 0].max
      end

      # Finds the cursor that has +skip+ messages at or below it by a binary search over the sequences, as NATS can't
      # jump to the Nth message: about log2(last sequence) lookups, none of which read a message.
      #
      # @param skip [Integer] how many messages come before the page
      # @param total [Integer] the stream's messages, when already known
      # @return [Integer] the sequence to read +after+; 0 when nothing is skipped
      def cursor_after(skip, total: self.total)
        return 0 unless skip.positive?

        low = 0
        high = info[:state].last_seq.to_i
        while low < high
          mid = (low + high) / 2
          total - pending_from(mid + 1) >= skip ? high = mid : low = mid + 1
        end
        low
      end

      # Reads one job by its sequence, skipping cron templates so they can't be shown or retried as jobs.
      #
      # @param seq [Integer]
      # @return [Job, nil] nil when the message is gone or is a cron schedule template
      def message(seq)
        job = Job.new(name, client.get_message(name, seq: seq, direct: true))
        return if job.subject.to_s.start_with?(Cron::Entry::SUBJECT_PREFIX)

        job
      rescue NATS::JetStream::Error::NotFound
        # nop, acked/nacked
      end

      # Republishes the job at +seq+ to its +X-Subject+ and deletes it here.
      #
      # @param seq [Integer]
      # @return [void]
      def retry(seq)
        job = message(seq)
        return unless job

        client.publish(job.x_subject, job.message.data)
        delete(seq)
      end

      # Deletes the message at +seq+, to drop a job from the web UI or after {#retry} republished it.
      #
      # @param seq [Integer]
      # @return [Hash] the JetStream API response
      def delete(seq)
        client.delete_message(name, seq)
      end

      # Marks the stream paused, so workers stop fetching from it.
      #
      # @return [void]
      def pause!
        client.pause_stream(name)
      end

      # Clears the paused mark, so workers fetch from the stream again once their cached pause check expires.
      #
      # @return [void]
      def unpause!
        client.unpause_stream(name)
      end

      # Tells whether the stream carries the mark {#pause!} sets; workers check it, cached for a few seconds,
      # before fetching.
      #
      # @return [Boolean] false when the server doesn't answer in time
      def paused?
        info[:config].metadata&.[](:"_cosmo.paused") == "true"
      rescue NATS::IO::Timeout
        false
      end

      private

      # Page +page+ holds the first +limit+ jobs from +(page - 1) * limit+ sequences after the first one.
      def messages_asc(page, limit)
        offset(info[:state].first_seq.to_i + ((page - 1) * limit)).first(limit)
      end

      # Page +page+ holds the +limit+ messages ending +(page - 1) * limit+ messages below the newest one, counted by the
      # server rather than by sequence so a run of deleted messages at the top can't leave a page empty. Read forward
      # and reversed, as direct gets can't walk a stream backwards.
      def messages_desc(page, limit)
        total = self.total
        skip = [total - (page * limit), 0].max
        count = total - ((page - 1) * limit) - skip
        return [] unless count.positive?

        offset(cursor_after(skip, total:) + 1).first(count).reverse
      end

      def scan_range
        data = info
        state = data[:state]
        current = @offset || state.first_seq.to_i
        subjects = Array(data[:config].subjects).reject { _1.start_with?(Cron::Entry::SUBJECT_PREFIX) }
        [current, state.last_seq.to_i, subjects]
      end

      # Lowest-seq message at or after current across all job subject filters,
      # caching each subject's next candidate so it isn't re-queried every step.
      def next_candidate(subjects, candidates, current)
        subjects.each do |subject|
          next if candidates.key?(subject)

          candidates[subject] = next_message(subject, current)
        end

        candidates.compact.min_by { |_, msg| msg.seq.to_i }
      end

      # Jump straight to the next message on the subject after seq, skipping any acked/deleted gaps
      def next_message(subject, seq)
        Job.new(name, client.get_message(name, next: true, seq: seq, subject: subject, direct: true))
      rescue NATS::JetStream::Error::NotFound
        nil
      end

      def client
        self.class.client
      end
    end
  end
end

# frozen_string_literal: true

module Cosmo
  module Continuable
    # Wakes a waiting {Continuable} job: as a delayed job when its time comes, and as the callback of the batch it
    # waits for.
    class Wake
      include Cosmo::Job

      # Wakes a waiting job when its time comes: the end of an +in:+/+at:+ wait, or an +await+ timeout.
      #
      # @param jid [String] the waiting job's id
      # @param token [Integer] which wait of the job this wakes
      # @param reason [String] +time+ or +timeout+
      # @return [void]
      def perform(jid, token, reason)
        Continuable.wake(jid, token, reason)
      end

      # Wakes a job once the batch it fanned out completes, so its next step runs.
      #
      # @param _status [Hash] the batch's counts
      # @param options [Hash] +jid+ and +token+
      # @return [void]
      def on_complete(_status, options)
        Continuable.wake(options[:jid], options[:token], "batch")
      end
    end
  end
end

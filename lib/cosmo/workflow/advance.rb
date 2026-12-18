# frozen_string_literal: true

module Cosmo
  module Workflow
    # The {Batch} callback on every node's batch: once a node is done, it starts the nodes that were only waiting for
    # it, or releases the run when nothing more can start.
    class Advance
      # Starts every node of the run whose nodes it runs after are all done, and releases the run once none is left
      # to start or still running.
      #
      # @param _status [Hash] the node batch's +bid+, +total+, +succeeded+ and +failed+
      # @param options [Hash] +run+, given by {Workflow.start}
      # @return [void]
      def on_complete(_status, options)
        Workflow.advance(options[:run])
      end
    end
  end
end

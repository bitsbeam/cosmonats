# frozen_string_literal: true

module Cosmo
  module Chain
    # The {Batch} callback on every link's batch: once a link is done without failures, it starts the next link the
    # run recorded, or after the last link or a failure releases the run, so the run completes.
    class Advance
      # Starts the run's next link when this one had no failures; otherwise, or after the last link, releases the run.
      #
      # @param status [Hash] the link batch's +bid+, +total+, +succeeded+ and +failed+
      # @param options [Hash] +run+ and +link+, given by {Chain.link}
      # @return [void]
      def on_complete(status, options)
        run = options[:run]
        link = following(run, options[:link]) if status[:failed].to_i.zero?
        link ? Chain.link(run, link) : Batch.find(run).release
      end

      # Finds the link after +name+ in the links the run stored in its batch meta.
      #
      # @param run [String] the run's batch id
      # @param name [String] a link
      # @return [Hash, nil] the link the run recorded after +name+, nil after the last one
      def following(run, name)
        links = Utils::Json.parse(Batch.kv.get("#{run}.meta")&.value)&.dig(:chain) || []
        index = links.index { |l| l[:name] == name }
        links[index + 1] if index
      end
    end
  end
end

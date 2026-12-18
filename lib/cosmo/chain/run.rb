# frozen_string_literal: true

module Cosmo
  module Chain
    # A chain being recorded by {Chain#chain}: a {Workflow::Run} whose every link runs after the one before it.
    class Run < Workflow::Run
      # Adds a link, run once the one before it is done:
      #
      #   link(ImportOrdersJob, id)                          # one job
      #   link(ImportOrdersJob.set(stream: :imports), id)    # with job options
      #   link([RenderPdfJob, id], [ExportCsvJob, id])       # jobs running side by side
      #   link(:import, ImportOrdersJob, id)                 # named, instead of after its first job's class
      #
      # @param parts [Array] an optional name, then a job class (or a {Job::Setter}) and its arguments, or several
      #   +[class, *args]+ arrays
      # @return [Run] self
      # @raise [Cosmo::ArgumentError] for a link without jobs or with more than {Workflow::JOB_LIMIT}, a class that
      #   isn't a {Job}, an invalid or repeated name, or more than {Workflow::NODE_LIMIT} links
      def link(*parts)
        name = parts.shift.to_s if parts.first.is_a?(Symbol) || parts.first.is_a?(String)
        name = name ? named(name) : unique(parts)
        add(name, parts, Array(nodes.last&.dig(:name)))
      end

      # The links added so far.
      #
      # @return [Array<Hash>] +name+, +after+ and +jobs+ of each link
      def links = nodes

      # What a run is called in errors.
      #
      # @return [String]
      def kind = "chain"

      # What one of its links is called in errors.
      #
      # @return [String]
      def part = "link"

      private

      def unique(parts)
        target = parts.first.is_a?(Array) ? parts.first.first : parts.first
        target = target.job_class if target.is_a?(Job::Setter)
        base = Utils::String.underscore(target.to_s.split("::").last.to_s).delete_suffix("_job")
        taken?(base) ? "#{base}_#{nodes.size + 1}" : base
      end
    end
  end
end

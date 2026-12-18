# frozen_string_literal: true

require "cosmo/web/controllers/application"

module Cosmo
  class Web
    module Controllers
      # The Batches tab and each batch's own page.
      class Batches < Application
        # A batch id as it can sit in a KV key, so no wildcard can widen the filter its children are read with.
        BID_FORMAT = %r{\A[-\w=/]+(\.[-\w=/]+)*\z}

        # Renders the batches page.
        #
        # @return [Array] the Rack response
        def index
          content_for :title, "Batches"
          content_for :subtitle, "Grouped jobs with a callback when the last one lands."
          ok render("batches/index", { query: query }, layout: true)
        end

        # Renders a batch's own page: the batch, and the batches nested in it or its workflow nodes.
        #
        # @return [Array] the Rack response
        def info
          return not_found unless bid

          content_for :title, "Batch"
          content_for :subtitle, "A batch and the batches nested in it."
          ok render("batches/index", { query: query }, layout: true)
        end

        # Renders the batches panel: one page of batches without a parent, or a batch with one page of its children,
        # and the links to the page's neighbours.
        #
        # @return [Array] the Rack response
        def _table
          return not_found if params.key?("bid") && !bid

          batch = API::Batch.new(bid) if bid
          nodes = batch&.workflow
          page = API::Batch.page(before: cursor("before"), after: cursor("after"), limit: limit(API::Batch::LIMIT), parent: bid) unless nodes
          ok render("batches/_table", { batch:, nodes:, page:, view:, query:, cursor: { before: cursor("before"), after: cursor("after") }.compact })
        end

        private

        def bid
          value = params["bid"].to_s
          value if value.match?(BID_FORMAT)
        end

        def view
          params["view"] == "table" ? "table" : "cards"
        end

        def query
          { bid:, view:, limit: limit(API::Batch::LIMIT) }.compact
        end

        def cursor(name)
          Integer(params[name], exception: false)&.positive? ? params[name].to_i : nil
        end
      end
    end
  end
end

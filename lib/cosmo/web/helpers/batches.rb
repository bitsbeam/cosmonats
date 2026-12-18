# frozen_string_literal: true

module Cosmo
  class Web
    module Helpers
      # The Batches pages: batch and chain link states, links to a batch's own page, and its breadcrumb.
      module Batches
        # The most chain links a list row shows; the run's own page shows them all.
        STEPS = 6

        # Cuts a chain's links to the first STEPS, so a list row stays short; the view shows the rest as a +N count.
        #
        # @param links [Array<API::Batch::Link>]
        # @return [Array<API::Batch::Link>] the links a list row shows
        def steps(links)
          links.first(STEPS)
        end

        # The status a batch shows: open until it is finalized, then failed when any of its jobs failed, else success.
        #
        # @param batch [API::Batch]
        # @return [Array(String, String)] the batch's status label and its CSS color
        def batch_status(batch)
          return ["open", "var(--acc)"] unless batch.ready?

          batch.stats[:failed].to_i.positive? ? ["failed", "var(--warn)"] : ["success", "var(--ok)"]
        end

        # The label and color a chain link shows: green when done, red when failed, the accent while running, faint
        # otherwise.
        #
        # @param state [Symbol] a chain link's state, see {API::Batch::Link}
        # @return [Array(String, String)] its label and CSS color
        def link_status(state)
          tone = { done: "var(--ok)", failed: "var(--err)", running: "var(--acc)" }.fetch(state, "var(--faint)")
          [state.to_s, tone]
        end

        # How many nested batches a batch's page lists, counted without reading them: a chain run's links, those not
        # started included, or the batches nested in it.
        #
        # @param batch [API::Batch]
        # @return [Integer]
        def nested(batch)
          batch.meta[:chain]&.size || batch.nested_count
        end

        # Builds the link to a batch's own page, keeping the list view the user picked.
        #
        # @param bid [String]
        # @param view [String, nil] the list view to keep, +cards+ or +table+
        # @return [String] the URL of the batch's own page
        def batch_path(bid, view = nil)
          url_for("/batches/info", { bid:, view: }.compact)
        end

        # A batch's name linking to its own page, followed by a link out when +config.web.bid_link+ gives one.
        #
        # @param batch [API::Batch]
        # @param label [String] the text shown; the full id is its title
        # @param view [String, nil] the list view to keep, +cards+ or +table+
        # @return [String] the HTML
        def batch_link(batch, label: batch.bid, view: nil)
          html = %(<a class="mono strong" title="#{h(batch.bid)}" href="#{h(batch_path(batch.bid, view))}">#{h(label)}</a>)
          url = bid_url(bid: batch.bid, parent_id: batch.parent_id, description: batch.description)
          return html unless url

          %(#{html}<a class="ext" href="#{h(url)}" target="_blank" rel="noopener noreferrer" title="Open outside">↗</a>)
        end

        # Builds the breadcrumb on a batch's page, one entry per batch its nested id names.
        #
        # @param bid [String]
        # @return [Array<Array(String, String)>] the breadcrumb to a batch: each batch its id names, outermost first,
        #   as its id and its own name
        def batch_trail(bid)
          API::Batch.path(bid).map { |id| [id, id.split(".").last] }
        end
      end
    end
  end
end

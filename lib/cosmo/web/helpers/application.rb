# frozen_string_literal: true

require "cosmo/web/renderer"

module Cosmo
  class Web
    # Helpers the view templates use.
    module Helpers
      # Escaping, formatting and URL helpers for the views.
      module Application
        include Renderer

        # Seconds between htmx auto-refreshes. Override with COSMO_WEB_POLL_INTERVAL.
        POLL_INTERVAL = 5

        # How often the views refresh their panels, from COSMO_WEB_POLL_INTERVAL or POLL_INTERVAL; views put it in
        # +data-poll+.
        #
        # @return [Integer] seconds between htmx auto-refreshes
        def poll_interval
          @poll_interval ||= ENV.fetch("COSMO_WEB_POLL_INTERVAL", POLL_INTERVAL).to_i
        end

        # Renders a partial from within a view.
        #
        # @param template [String] the view, relative to Renderer::VIEWS_ROOT and without +.erb+
        # @param locals [Hash{Symbol => Object}, nil] the partial's instance variables
        # @return [String] the rendered HTML
        def render(template, locals = nil)
          defaults = { request: @request }
          locals = Hash(locals).merge(defaults)
          erb(template, locals)
        end

        # Formats a byte size in the largest unit (1 KB = 1024 B) that keeps it at 1 or more, to two decimals.
        #
        # @param bytes [Integer, String, nil]
        # @return [String] e.g. "0 B", "1.5 KB", "2.25 GB"
        def format_bytes(bytes)
          b = bytes.to_i
          return "0 B" if b.zero?

          sizes = %w[B KB MB GB TB]
          i = [(Math.log(b) / Math.log(1024)).floor, sizes.size - 1].min
          "#{(b / (1024.0**i)).round(2)} #{sizes[i]}"
        end

        # Groups an integer's digits in threes with commas.
        #
        # @param num [Integer, String]
        # @return [String] e.g. "1,234,567"
        def format_numbers(num)
          num.to_s.reverse.gsub(/(\d{3})(?=\d)/, "\\1,").reverse
        end

        # Formats Unix seconds in the web server's local time; a value that can't be read is shown as given.
        #
        # @param value [Numeric, String, nil] Unix seconds
        # @return [String] e.g. "2026-10-16 13:22:16", or "N/A" without a value
        def format_timestamp(value)
          return "N/A" unless value

          Time.at(value.to_f).strftime("%Y-%m-%d %H:%M:%S")
        rescue StandardError
          value.to_s
        end

        # Formats a duration in milliseconds, switching to seconds from 1 s and to two units from a minute.
        #
        # @param millis [Numeric, nil]
        # @return [String] e.g. "340 ms", "1.25 s", "2m 3s", "2h 41m", or "—" without a value
        def duration(millis)
          return "—" unless millis
          return "#{millis.round} ms" if millis < 1_000
          return "#{(millis / 1_000.0).round(2)} s" if millis < 60_000

          span((millis / 1_000).round)
        end

        # Formats the time from +value+ until now, for the views' "started" and "ago" columns.
        #
        # @param value [Time, Integer, String] the start, as a Time or Unix seconds
        # @return [String] the time since then, e.g. "45s", "3m 10s", "2h 5m", "1d 4h"
        def elapsed(value)
          span(Time.now.to_i - value.to_i)
        end

        # Formats a number of seconds in its two largest units, cut down rather than rounded.
        #
        # @param seconds [Integer]
        # @return [String] the two largest units, e.g. "45s", "3m 10s", "2h 5m", "1d 4h"
        def span(seconds)
          if seconds < 60
            "#{seconds}s"
          elsif seconds < 3600
            "#{seconds / 60}m #{seconds % 60}s"
          elsif seconds < 86_400
            "#{seconds / 3600}h #{(seconds % 3600) / 60}m"
          else
            "#{seconds / 86_400}d #{(seconds % 86_400) / 3600}h"
          end
        end

        # Formats how long ago a stream got its last message. NATS reports a zero time (year 1) for a stream that never
        # had one.
        #
        # @param state [NATS::JetStream::API::StreamState]
        # @return [String] e.g. "3m 10s ago", or "never" for a stream that has not received a message
        def last_message(state)
          time = Time.parse(state.last_ts.to_s)
          time.year > 1 ? "#{elapsed(time)} ago" : "never"
        rescue ArgumentError
          "never"
        end

        # Formats the time left until a scheduled job is due, in its largest whole unit.
        #
        # @param value [Numeric, String, nil] Unix seconds
        # @return [String] the time left, e.g. "45s", "3m", "2h", "1d", "Ready" once passed, or "N/A" without a value
        def time_until(value)
          return "N/A" unless value

          diff = value.to_f - Time.now.to_f
          return "Ready" if diff <= 0
          return "#{diff.to_i}s" if diff < 60
          return "#{(diff / 60).to_i}m" if diff < 3_600
          return "#{(diff / 3_600).to_i}h" if diff < 86_400

          "#{(diff / 86_400).to_i}d"
        end

        # Shortens a count to fit a badge or stat: millions as M, 10,000 and up as k, smaller numbers with commas.
        #
        # @param num [Integer, String, nil]
        # @return [String] e.g. "940", "18.9k", "1.28M"
        def compact_number(num)
          n = num.to_i
          return format("%.2fM", n / 1e6).sub(/\.?0+M\z/, "M") if n >= 1_000_000
          return format("%.1fk", n / 1e3).sub(/\.0k\z/, "k") if n >= 10_000

          format_numbers(n)
        end

        # Formats a duration in seconds in its largest unit with at most one decimal, for stream settings such as max
        # age.
        #
        # @param seconds [Numeric, nil]
        # @return [String] e.g. "45s", "30m", "7d", or "—" without a value
        def format_span(seconds)
          s = seconds.to_i
          return "—" unless s.positive?

          { 86_400 => "d", 3_600 => "h", 60 => "m" }.each { |size, unit| return "#{(s / size.to_f).round(1).to_s.delete_suffix(".0")}#{unit}" if s >= size }
          "#{s}s"
        end

        # A stable chart color per name, one of the palette's five hues: job streams take them in name order, so the
        # first five never share one, anything else by a hash of its name.
        #
        # @param name [String, Symbol]
        # @return [String] a CSS color, e.g. "var(--c2)"
        def hue(name)
          @hues ||= API::Stream.jobs.map(&:name).sort.each_with_index.to_h
          index = @hues.fetch(name.to_s) { Zlib.crc32(name.to_s) }
          "var(--c#{(index % 5) + 1})"
        end

        # The sidebar's pages; Crons shows only while scheduling is enabled, Metrics only while metrics are.
        #
        # @return [Array<Hash>] the sidebar entries, +:key+, +:label+ and +:path+, for the enabled pages
        def nav_items
          items = [%w[overview Overview /], %w[jobs Jobs /jobs], %w[streams Streams /streams]]
          items << %w[crons Crons /crons] if Config.scheduled.enabled
          items << %w[batches Batches /batches]
          items << %w[metrics Metrics /metrics] if Config.metrics.enabled
          items.map { |key, label, path| { key:, label:, path: } }
        end

        # Names the sidebar entry to highlight: the path's first segment, with the process pages under Overview.
        #
        # @return [String] the nav key of the page being rendered
        def current_section
          path = @request.path_info
          return "overview" if path.empty? || path == "/" || path.start_with?("/processes")

          path.split("/")[1].to_s
        end

        # Describes the NATS server for the sidebar's connection box, which shows NATS as unreachable when this is
        # empty: while the circuit is open or the client can't tell.
        #
        # @return [Hash] the connected NATS server's +:url+, +:name+ and +:version+, empty while unknown
        def nats_server
          return {} if Web::Circuit.instance.open?

          connection = Client.instance.nc
          info = connection.server_info || {}
          uri = connection.connected_server
          name = info[:server_name] unless info[:server_name] == info[:server_id]
          { url: uri && "#{uri.host}:#{uri.port}", name:, version: info[:version] }.compact
        rescue StandardError
          {}
        end

        # Escapes a value for HTML text or an attribute, for views that print data from NATS or the request.
        #
        # @param value [Object]
        # @return [String] the value, HTML-escaped
        def h(value)
          Rack::Utils.escape_html(value.to_s)
        end

        # Escapes a value for a URL query string, as the +config.web+ link templates do with ids.
        #
        # @param value [Object]
        # @return [String] the value, URL-escaped
        def u(value)
          Rack::Utils.escape(value.to_s)
        end

        # Build the list of page numbers to render around the current page, with
        # `:gap` markers where numbers are skipped.
        #   pages(5, 20) # => [1, :gap, 3, 4, 5, 6, 7, :gap, 20]
        #
        # @param page [Integer] the current page
        # @param total_pages [Integer]
        # @param window [Integer] pages shown on each side of the current one
        # @return [Array<Integer, Symbol>] empty for a single page
        def pages(page, total_pages, window: 2)
          return [] if total_pages <= 1

          previous = nil
          candidates = ([1, total_pages] + ((page - window)..(page + window)).to_a).grep(1..total_pages).uniq.sort
          candidates.each_with_object([]) do |p, result|
            pagination_fill_gap(result, previous, p)
            result << p
            previous = p
          end
        end

        # Tells whether the request is for exactly this route, mount prefix left out; an empty path counts as "/".
        #
        # @param path [String] a mount-relative route
        # @return [Boolean] whether the request is for exactly this route
        def current_page?(path)
          request_path = @request.path_info
          request_path = "/" if request_path.empty?
          request_path == path
        end

        # Tells whether the request falls under any of these routes, mount prefix left out.
        #
        # @param values [Array<String>] mount-relative route prefixes
        # @return [Boolean] whether the request path starts with any of them
        def path_prefix?(*values)
          values.any? { |v| @request.path_info.start_with?(v) }
        end

        # Tells whether the request came from this route, comparing the referrer's path without the mount prefix.
        #
        # @param path [String] a mount-relative route
        # @return [Boolean] whether the request's referrer is this route
        def referrer?(path)
          referrer_uri  = URI(@request.referrer)
          referrer_path = referrer_uri.path
          script_name   = @request.script_name
          referrer_path = referrer_path.delete_prefix(script_name) if script_name && !script_name.empty?
          referrer_path = "/" if referrer_path.empty?
          referrer_path == path
        end

        private

        def pagination_fill_gap(result, previous, page)
          return unless previous

          result << (previous + 1) if page - previous == 2
          result << :gap if page - previous > 2
        end
      end
    end
  end
end

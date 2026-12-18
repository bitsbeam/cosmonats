# frozen_string_literal: true

module Cosmo
  class Web
    # Geometry for the Overview's throughput chart: an area line of the successful runs per day and a bar per day for
    # the failed ones, drawn into a viewBox the page stretches to its width, axes and hover targets laid out in percent.
    class Throughput
      # The chart's width in viewBox units.
      WIDTH = 1000
      # The chart's height in viewBox units.
      HEIGHT = 220
      # The height the line can use.
      PLOT = 214
      # The height the failure bars can use.
      FAILED = 54
      # The widest a bar gets.
      BAR = 22
      # Grid lines above the zero line.
      TICKS = 3
      # The most labels on the x axis.
      LABELS = 5

      # Sets the y axis from the day with the most successful runs, rounded up to a round number, and scales the failure
      # bars to the day with the most failures.
      #
      # @param series [Array<Hash>] +{ date:, count:, failed:, exec_ms: }+ per day, oldest first
      def initialize(series)
        @series = series
        @top = top(series.map { _1[:count] }.max.to_i)
        @failed_top = [series.map { _1[:failed] }.max.to_i, 1].max
      end

      # Tells whether no day had a run, successful or failed, so the view shows an empty state instead of the chart.
      #
      # @return [Boolean]
      def empty?
        @series.all? { _1[:count].zero? && _1[:failed].zero? }
      end

      # Builds the SVG path of the line through each day's successful runs.
      #
      # @return [String] the path of the runs line
      def line
        @series.each_with_index.map { |day, index| "#{index.zero? ? "M" : "L"}#{x(index)} #{y(day[:count])}" }.join(" ")
      end

      # Builds the SVG path that fills the space under the runs line, closed along the bottom edge.
      #
      # @return [String] the path of the area under the runs line
      def area
        "#{line} L#{x(@series.size - 1)} #{HEIGHT} L#{x(0)} #{HEIGHT} Z"
      end

      # Builds the SVG path of the failure bars along the bottom, on their own scale up to FAILED units tall.
      #
      # @return [String] the path of the failure bars, one per day with failures
      def failures
        width = ((WIDTH / [@series.size, 1].max.to_f) * 0.42).clamp(2, BAR).round(1)
        @series.each_with_index.filter_map do |day, index|
          next if day[:failed].zero?

          height = [(day[:failed] / @failed_top.to_f) * FAILED, 1].max.round(1)
          "M#{(x(index) - (width / 2)).round(1)} #{HEIGHT} v#{-height} h#{width} v#{height} Z"
        end.join(" ")
      end

      # Builds the SVG path of the grid lines across the chart, one per tick from the zero line up.
      #
      # @return [String] the path of the horizontal grid lines
      def grid
        (0..TICKS).map { "M0 #{(HEIGHT - (PLOT * _1 / TICKS.to_f)).round(1)} H#{WIDTH}" }.join(" ")
      end

      # The successful runs the y axis prints beside each grid line.
      #
      # @return [Array<Integer>] the y axis values, top down
      def ticks
        TICKS.downto(0).map { (@top * _1 / TICKS.to_f).round }
      end

      # Up to LABELS dates as month/day, spread from the first day to the last.
      #
      # @return [Array<String>] the x axis labels, evenly spread
      def labels
        count = [LABELS, @series.size].min
        return [] if count.zero?

        (0...count).map { label(@series[count == 1 ? 0 : ((@series.size - 1) * _1 / (count - 1).to_f).round][:date]) }
      end

      # The hover targets the view lays over the chart: a column per day centered on its point on the line, with the
      # tooltip's date and numbers.
      #
      # @return [Array<Hash>] per day the hover column +left+/+width+ and the dot +top+, in percent, with the numbers
      def points
        slot = 100.0 / [@series.size, 1].max
        @series.each_with_index.map do |day, index|
          center = @series.size == 1 ? 50.0 : x(index) / WIDTH * 100
          day.merge(left: (center - (slot / 2)).round(2), width: slot.round(2), center: center,
                    top: (y(day[:count]) / HEIGHT * 100).round(2), label: label(day[:date]))
        end
      end

      private

      def x(index)
        return WIDTH / 2.0 if @series.size == 1

        (index * WIDTH / (@series.size - 1).to_f).round(1)
      end

      def y(value)
        (HEIGHT - (value / @top.to_f * PLOT)).round(1)
      end

      # The smallest "nice" axis maximum (1, 2 or 5 times a power of ten per tick) at or above +max+.
      def top(max)
        return TICKS if max.zero?

        raw = max / TICKS.to_f
        magnitude = 10**Math.log10(raw).floor
        step = [1, 2, 5, 10].map { _1 * magnitude }.find { _1 >= raw }
        step * TICKS
      end

      def label(date)
        "#{date[4, 2]}/#{date[6, 2]}"
      end
    end
  end
end

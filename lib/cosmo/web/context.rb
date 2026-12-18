# frozen_string_literal: true

require "cosmo/web/helpers/application"
require "cosmo/web/helpers/batches"
require "cosmo/web/helpers/links"
require "cosmo/web/helpers/markup"

module Cosmo
  class Web
    # What a view template can use: its locals, the view helpers and +content_for+.
    class Context
      include Helpers::Application
      include Helpers::Batches
      include Helpers::Links
      include Helpers::Markup

      # @param locals [Hash{Symbol => Object}] set as instance variables the view reads
      # @param content_for [Hash{Symbol => String}, nil] the blocks the layout yields
      def initialize(locals, content_for = nil)
        @content_for = Hash(content_for)
        locals.each { |k, v| instance_variable_set("@#{k}", v) }
      end

      # @param name [Symbol]
      # @return [String, nil] the content captured under +name+
      def content_for(name)
        @content_for[name]
      end

      # @param name [Symbol]
      # @return [Boolean] whether content was captured under +name+
      def content_for?(name)
        @content_for.key?(name)
      end
    end
  end
end

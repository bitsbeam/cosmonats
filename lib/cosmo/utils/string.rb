# frozen_string_literal: true

module Cosmo
  module Utils
    # Turning class names into subject tokens, and back into classes.
    module String
      module_function

      # Turns a class name into the token used in subjects and stream names: +::+ becomes +-+ and CamelCase becomes
      # snake_case.
      #
      # @param value [String, Symbol, Class] e.g. "Cosmo::SendEmailJob"
      # @return [String] e.g. "cosmo-send_email_job"
      def underscore(value)
        value
          .to_s
          .gsub("::", "-")
          .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
          .gsub(/([a-z\d])([A-Z])/, '\1_\2')
          .downcase
      end

      # Looks up a class by name without raising, for a payload naming a class this process may not have loaded.
      #
      # @param value [String] a constant name
      # @return [Object, nil] the constant, or nil when it is not defined
      def safe_constantize(value)
        Object.const_get(value)
      rescue NameError
        # nop
      end
    end
  end
end

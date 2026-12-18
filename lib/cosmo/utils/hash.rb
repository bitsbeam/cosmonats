# frozen_string_literal: true

module Cosmo
  module Utils
    # Key conversion, deep merge and deep copy for hashes.
    module Hash
      module_function

      # Symbolizes hash keys in place, recursing into nested hashes and arrays.
      #
      # @param obj [Object]
      # @return [Object] +obj+, mutated
      # @raise [ArgumentError] when a key cannot be converted to a symbol
      def symbolize_keys!(obj)
        case obj
        when ::Hash
          obj.keys.each do |key|
            raise ArgumentError, "key cannot be converted to symbol" unless key.respond_to?(:to_sym)

            sym = key.to_sym
            value = obj.delete(key)
            obj[sym] = symbolize_keys!(value)
          end
          obj
        when ::Array
          obj.map! { |v| symbolize_keys!(v) }
        else
          obj
        end
      end

      # Stringifies hash keys, recursing into nested hashes and arrays.
      #
      # @param obj [Object]
      # @return [Object] a copy of +obj+
      def stringify_keys(obj)
        case obj
        when ::Hash
          obj.each_with_object({}) do |(key, value), result|
            result[key.to_s] = stringify_keys(value)
          end
        when ::Array
          obj.map { |v| stringify_keys(v) }
        else
          obj
        end
      end

      # Nested hashes merge recursively, +other+ winning; any other value in +other+ replaces the one in +base+.
      #
      # @param base [::Hash]
      # @param other [::Hash]
      # @return [::Hash] a new hash
      def deep_merge(base, other)
        base.merge(other) { |_, old, new| old.is_a?(::Hash) && new.is_a?(::Hash) ? deep_merge(old, new) : new }
      end

      # deep dup
      #
      # @param hash [Object] a Marshal-able value
      # @return [Object] a deep copy of +hash+
      def dup(hash)
        Marshal.load(Marshal.dump(hash))
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Dev
  # A span since something happened, as a report reads it: `12m`, `5h`,
  # `41d` — the largest unit that fits, rounded down.
  module ElapsedTime
    extend T::Sig

    class << self
      extend T::Sig

      # @param seconds [Numeric]
      # @return [String]
      sig { params(seconds: Numeric).returns(String) }
      def format(seconds)
        case seconds
        when 0...3600 then "#{(seconds / 60).to_i}m"
        when 3600...86_400 then "#{(seconds / 3600).to_i}h"
        else "#{(seconds / 86_400).to_i}d"
        end
      end
    end
  end
end

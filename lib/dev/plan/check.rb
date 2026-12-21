# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issue_ref"

module Dev
  module Plan
    # One finding of `graph --check`: a failure the plan does not build
    # until fixed, or a notice reported and never blocking. Carried on the
    # snapshot as `checks[]` (`level`, `ref`, `message`), so a surface
    # refuses with dev's reasons and adds none of its own.
    class Check
      extend T::Sig
      include Dev::ValueEquality::Derived

      class Level < T::Enum
        enums do
          Failure = new("failure")
          Notice = new("notice")
        end
      end

      sig { returns(Level) }
      attr_reader :level

      # @return [IssueRef, nil] the issue the finding is about; nil for one about the graph
      sig { returns(T.nilable(IssueRef)) }
      attr_reader :ref

      sig { returns(String) }
      attr_reader :message

      sig { params(level: Level, message: String, ref: T.nilable(IssueRef)).void }
      def initialize(level:, message:, ref: nil)
        @level = level
        @message = message
        @ref = ref
      end

      sig { returns(T::Boolean) }
      def failure?
        level == Level::Failure
      end

      # @return [String] "failure: owner/repo#n: message"
      sig { returns(String) }
      def to_s
        "#{[level.serialize, ref&.to_s].compact.join(" ")}: #{message}"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [level, ref, message]
      end
    end
  end
end

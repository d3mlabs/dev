# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Plan
    # The agent's statement that a node is complete without a change to
    # this repository (dev#1244): the last line of its final message,
    # `Complete: <reason>`. A pass that changed nothing ends in a completed
    # closure only on this line — the absence of a diff cannot tell *there
    # was nothing to do* from *I did nothing*, so the claim is one the
    # agent has to write, with a reason it has to give, and the comment
    # records it. Nothing else in the message is read: a `Complete:` line
    # above the last, or one with nothing after the colon, is no
    # completion.
    class Completion
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The line's spelling, as the brief asks for it.
      PREFIX = "Complete:"
      LINE = /\A#{PREFIX}(?<reason>.*)\z/

      # @return [String] why the work already exists; never empty
      sig { returns(String) }
      attr_reader :reason

      sig { params(reason: String).void }
      def initialize(reason:)
        @reason = reason
      end

      class << self
        extend T::Sig

        # The completion a message ends on, if it does.
        #
        # @param text [String] the agent's final message
        # @return [Completion, nil] nil for a message whose last line is not
        #   a `Complete:` line with a reason
        sig { params(text: String).returns(T.nilable(Completion)) }
        def in_message(text)
          last_line = text.strip.lines.last.to_s.strip
          match = LINE.match(last_line)
          return nil if match.nil?

          reason = T.must(match[:reason]).strip
          reason.empty? ? nil : new(reason: reason)
        end
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [reason]
      end
    end
  end
end

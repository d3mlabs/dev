# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issue_ref"

module Dev
  module Plan
    # The HTML comment a node's PR body ends in:
    # `<!-- dev:build-node owner/repo#n base:<sha> model:<id> parent-synced-at:<instant> -->`.
    # The facts a later reader recovers from the PR alone: which node, the
    # commit the pass stood on, the model that built it, and the parent
    # body's `synced_at` it read — so a parent edit after dispatch is
    # recoverable against the PR (plans#104, *Drift while a node runs*).
    class BuildStamp
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The text is not a stamp.
      class MalformedStampError < ArgumentError; end

      MARKER = "dev:build-node"
      NONE = "none"
      PATTERN = /<!-- #{MARKER} (?<node>\S+) base:(?<base>\S+) model:(?<model>\S+) parent-synced-at:(?<synced_at>\S+) -->/

      sig { returns(IssueRef) }
      attr_reader :node

      # @return [String] the commit the pass stood on
      sig { returns(String) }
      attr_reader :base

      # @return [String, nil] the resolved model id; nil when the agent's
      #   own default ran
      sig { returns(T.nilable(String)) }
      attr_reader :model

      # @return [String, nil] the parent body's `synced_at`; nil for a node
      #   with no parent
      sig { returns(T.nilable(String)) }
      attr_reader :parent_synced_at

      sig { params(node: IssueRef, base: String, model: T.nilable(String), parent_synced_at: T.nilable(String)).void }
      def initialize(node:, base:, model:, parent_synced_at:)
        @node = node
        @base = base
        @model = model
        @parent_synced_at = parent_synced_at
      end

      class << self
        extend T::Sig

        # Read the stamp back out of a PR body.
        #
        # @param text [String]
        # @return [BuildStamp]
        # @raise [MalformedStampError] when the text carries none
        sig { params(text: String).returns(BuildStamp) }
        def parse(text)
          match = PATTERN.match(text)
          raise MalformedStampError, "no #{MARKER} stamp in the text" unless match

          new(
            node: IssueRef.parse(T.must(match[:node]), default_repo: ""),
            base: T.must(match[:base]),
            model: none_to_nil(T.must(match[:model])),
            parent_synced_at: none_to_nil(T.must(match[:synced_at])),
          )
        end

        private

        sig { params(value: String).returns(T.nilable(String)) }
        def none_to_nil(value)
          value == NONE ? nil : value
        end
      end

      sig { returns(String) }
      def to_s
        "<!-- #{MARKER} #{node} base:#{base} model:#{model || NONE} parent-synced-at:#{parent_synced_at || NONE} -->"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [node, base, model, parent_synced_at]
      end
    end
  end
end

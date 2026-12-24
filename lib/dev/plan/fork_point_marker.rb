# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "build_stamp"
require_relative "issue_ref"

module Dev
  module Plan
    # The HTML comment ai-flow's `/build` reads a PR's rebases from:
    # `<!-- ai-flow:build #n base:<sha> -->` — the issue the PR implements
    # and the commit the branch was cut from, the sha everything above is
    # the branch's own. ai-flow moves the sha to the base head after each
    # rebase it makes. Without it, a rebase forks from the merge-base with
    # the base, which for a branch cut on a dependency's head falls below
    # the dependency's commits once that dependency was itself rebased
    # (dev#1189): the squash before the rebase then folds the dependency
    # into the branch and takes its message. The pass's PR body carries
    # the marker beside dev's own stamp, whose `base:` keeps meaning the
    # commit the pass stood on.
    class ForkPointMarker
      extend T::Sig
      include Dev::ValueEquality::Derived

      MARKER = "ai-flow:build"

      sig { returns(IssueRef) }
      attr_reader :node

      # @return [String] the commit the branch was cut from
      sig { returns(String) }
      attr_reader :base

      # @param node [IssueRef] the node the PR implements
      # @param base [String] the commit the branch was cut from
      sig { params(node: IssueRef, base: String).void }
      def initialize(node:, base:)
        @node = node
        @base = base
      end

      class << self
        extend T::Sig

        # @param stamp [BuildStamp] the pass's stamp: its node, the commit it stood on
        # @return [ForkPointMarker]
        sig { params(stamp: BuildStamp).returns(ForkPointMarker) }
        def of(stamp)
          new(node: stamp.node, base: stamp.base)
        end
      end

      sig { returns(String) }
      def to_s
        "<!-- #{MARKER} ##{node.number} base:#{base} -->"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [node, base]
      end
    end
  end
end

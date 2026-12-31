# typed: strict
# frozen_string_literal: true

require "set"
require_relative "body"
require_relative "brief"
require_relative "github_pull_requests"
require_relative "issue_ref"
require_relative "node"
require_relative "provenance"
require_relative "reach"
require_relative "store"

module Dev
  module Plan
    # Reads what a node's Brief renders: the blockers off the reach, each
    # one's PR off GitHub, the ancestors up the parent chain off the store,
    # and the provenance verdict on every body that enters by edge. The
    # Brief is the pure half; this is the half that asks the ports.
    class BriefAssembler
      extend T::Sig

      # What the brief says of a blocker whose body carries no Provides.
      UNTEMPLATED_PROVIDES = "(no Provides section — the issue is not templated; its PR is the contract)"

      # @param store [Store] where ancestors beyond the reach are read
      # @param pull_requests [GithubPullRequests] where a blocker's PR is read
      # @param provenance [Provenance] the gate on bodies entering by edge
      sig { params(store: Store, pull_requests: T.untyped, provenance: Provenance).void }
      def initialize(store:, pull_requests:, provenance:)
        @store = store
        @pull_requests = pull_requests
        @provenance = provenance
      end

      # @param reach [Reach] the plan's reach, the node and its blockers loaded
      # @param node [Node] the node being built
      # @param bases [Array<String>] the refs the checkout stands on
      # @param rework [Brief::Rework, nil] the rework the pass is, when it is one (dev#1333)
      # @return [Brief]
      sig { params(reach: Reach, node: Node, bases: T::Array[String], rework: T.nilable(Brief::Rework)).returns(Brief) }
      def assemble(reach, node, bases:, rework: nil)
        Brief.new(
          node: node,
          dependencies: node.blocked_by.select { |ref| reach.include?(ref) }.map { |ref| dependency_of(reach.node(ref)) },
          ancestors: ancestors_of(reach, node),
          siblings: siblings_of(reach, node),
          bases: bases,
          rework: rework,
        )
      end

      private

      # @param blocker [Node]
      # @return [Brief::Dependency]
      sig { params(blocker: Node).returns(Brief::Dependency) }
      def dependency_of(blocker)
        Brief::Dependency.new(
          ref: blocker.ref,
          title: blocker.title,
          provides: trusted?(blocker) ? provides_of(blocker) : nil,
          pull_request: pull_request_of(blocker),
        )
      end

      # @param blocker [Node]
      # @return [String] its Provides as written, or the untemplated note
      sig { params(blocker: Node).returns(String) }
      def provides_of(blocker)
        return UNTEMPLATED_PROVIDES unless blocker.templated?

        blocker.body.provides.map { |contract| "- #{contract.text}" }.join("\n")
      end

      # @param blocker [Node]
      # @return [Brief::PullRequestContext, nil]
      sig { params(blocker: Node).returns(T.nilable(Brief::PullRequestContext)) }
      def pull_request_of(blocker)
        pull_request = blocker.pull_request
        return nil if pull_request.nil?

        detail = @pull_requests.fetch(pull_request.url)
        Brief::PullRequestContext.new(url: pull_request.url, summary: detail.body, diff: @pull_requests.diff(pull_request.url))
      end

      # The parent chain, nearest first: the plan the node is a sub-issue
      # of, then its parent, up to a root. Read off the reach where it
      # loaded them, off the store beyond.
      #
      # @param reach [Reach]
      # @param node [Node]
      # @return [Array<Brief::Ancestor>]
      sig { params(reach: Reach, node: Node).returns(T::Array[Brief::Ancestor]) }
      def ancestors_of(reach, node)
        ancestors = T.let([], T::Array[Brief::Ancestor])
        seen = T.let(Set.new, T::Set[IssueRef])
        parent = T.let(node.parent, T.nilable(IssueRef))
        while parent && seen.add?(parent)
          root = reach.include?(parent) ? reach.node(parent) : @store.fetch(parent).root
          ancestors << ancestor_of(root)
          parent = root.parent
        end
        ancestors
      end

      # @param root [Node] a plan's root
      # @return [Brief::Ancestor]
      sig { params(root: Node).returns(Brief::Ancestor) }
      def ancestor_of(root)
        trusted = trusted?(root)
        Brief::Ancestor.new(
          ref: root.ref,
          title: root.title,
          tldr: trusted ? root.body.tldr : nil,
          key_decisions: trusted ? root.body.key_decisions : nil,
        )
      end

      # The titles of the node's plan's other nodes. They ride the
      # write-gated sub-issue attachment, so no body gate applies.
      #
      # @param reach [Reach]
      # @param node [Node]
      # @return [Array<String>]
      sig { params(reach: Reach, node: Node).returns(T::Array[String]) }
      def siblings_of(reach, node)
        parent = node.parent
        plan = parent && reach.plans[parent]
        return [] if plan.nil?

        plan.nodes.reject { |sibling| sibling.ref == node.ref }.map(&:title)
      end

      # @param node [Node] a node whose body enters the brief by edge
      # @return [Boolean]
      sig { params(node: Node).returns(T::Boolean) }
      def trusted?(node)
        @provenance.trusted?(node.author, owner_repo: node.repo)
      end
    end
  end
end

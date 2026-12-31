# typed: strict
# frozen_string_literal: true

require "set"
require_relative "body"
require_relative "check"
require_relative "closure"
require_relative "issue_ref"
require_relative "node"
require_relative "plan"
require_relative "reach"
require_relative "topology"

module Dev
  module Plan
    # What a valid plan is (plans#104, *what a valid plan is*): the rules
    # `graph --check` applies to every plan the reach checks — the ref's,
    # each sub-plan under `--deep`, every open plan under `--org`. Read
    # from bodies' `### Scope` sections and GitHub's sub-issues and edges,
    # nothing else.
    #
    # Failures — the plan does not build until fixed: a staged, unapplied
    # `## Subtasks` spec; a cycle in `blocked_by`; a Consumes entry with no
    # matching Provides on a `blocked_by` target, or naming an opaque
    # issue; a templated node with an empty goal, Success criteria or
    # Provides; a manual node naming neither a command nor an observable
    # end state; a split plan with a root Provides entry no child
    # realizes; a child routed outside `Target repos:`; an issue the
    # caller cannot read; a sink whose Provides realizes no root entry; an
    # `### Amends` entry without its *(done <date>)* mark.
    #
    # Notices — reported, never blocking: an opaque node; a node whose
    # title or In reads as editing a plan body; a templated leaf with
    # several Provides entries and a human step in its Rollout; a `Target
    # repos:` entry no child routes to; a manual node with no assignee; a
    # `blocked_by` edge to an issue outside the plan's subtree (a
    # sub-plan's node is within it); a node closed as completed with no
    # PR.
    #
    # Whether a node's repo can run it (a stub, a runner) is the
    # executor's verdict, not the store's: the driver reads it there.
    class Checks
      extend T::Sig

      # @param reach [Reach]
      sig { params(reach: Reach).void }
      def initialize(reach:)
        @reach = reach
        @checks = T.let([], T::Array[Check])
        @seen = T.let(Set.new, T::Set[IssueRef])
      end

      # @return [Array<Check>] failures and notices, plan by plan
      sig { returns(T::Array[Check]) }
      def call
        @checks = []
        @seen = Set.new
        @reach.checked.each { |root| check_plan(T.must(@reach.plans[root])) }
        @reach.unreadable.each { |ref, reason| failure(ref, "cannot be read: #{reason}") }
        check_cycles
        @checks
      end

      private

      sig { params(plan: Plan).void }
      def check_plan(plan)
        root = plan.root
        if root.body.staged_subtasks?
          failure(root.ref, "a staged `#{Body::SUBTASKS_HEADING}` section is not applied — `dev plan split #{root.ref} --apply` applies it, or delete the section")
        end
        unreadable_children(plan)
        [root, *plan.nodes].each { |node| check_body(node) }
        check_split(plan) unless plan.leaf?
        check_routing(plan)
        plan.nodes.each { |node| check_node(node, plan) }
        notice_split_candidate(root) if plan.leaf?
      end

      # The rules every body answers, root or node — once per issue, since
      # a sub-plan is a node of its parent and a root of its own.
      sig { params(node: Node).void }
      def check_body(node)
        return unless @seen.add?(node.ref)

        body = node.body
        if body.templated?
          failure(node.ref, "its Problem / Opportunity section is empty") if body.goal.empty?
          failure(node.ref, "its Success criteria are empty") if body.success_criteria.empty?
          failure(node.ref, "its Provides is empty") if body.provides.empty?
          body.provides.select { |contract| contract.name.nil? }.each do |contract|
            failure(node.ref, "Provides entry \"#{contract.text}\" has no leading `name` — write it as `name` — what it is")
          end
          body.consumes.each { |consumption| check_consumption(node, consumption) }
        else
          notice(node.ref, "is opaque (no `### Scope` subsections) — no contract to check")
        end
        body.amends.reject(&:done?).each do |amendment|
          failure(node.ref, "`#{Body::AMENDS_HEADING}` entry \"#{amendment.text}\" lacks its (done <date>) mark — make the edit, then mark it")
        end
        notice(node.ref, "reads as editing a plan body — a spec edit is an `#{Body::AMENDS_HEADING}` entry, not a node") if body.reads_as_plan_edit?
      end

      # A Consumes entry rides a `blocked_by` edge and names a contract the
      # target's Provides declares.
      sig { params(node: Node, consumption: Body::Consumption).void }
      def check_consumption(node, consumption)
        name = consumption.name
        if name.nil?
          failure(node.ref, "Consumes entry \"#{consumption.text}\" has no leading `name` — write it as `name` — <ref>")
          return
        end

        unedged = consumption.refs.reject { |ref| node.blocked_by.include?(ref) }
        unedged.each { |ref| failure(node.ref, "Consumes `#{name}` names #{ref} with no blocked_by edge to it") }
        targets = consumption.refs.empty? ? node.blocked_by : consumption.refs
        return if targets.any? { |target| provides?(target, name) }

        opaque = targets.select { |target| @reach.include?(target) && !@reach.node(target).templated? }
        if opaque.any?
          what = opaque.size == 1 ? "an opaque issue" : "opaque issues"
          failure(node.ref, "Consumes `#{name}` names #{opaque.join(", ")}, #{what} with no Provides to match")
        elsif targets.empty?
          failure(node.ref, "Consumes `#{name}` names no issue and the node has no blocked_by edge")
        else
          failure(node.ref, "Consumes `#{name}` matches no Provides entry of #{targets.join(", ")}")
        end
      end

      # @return [Boolean] whether the issue is loaded, templated and Provides `name`
      sig { params(ref: IssueRef, name: String).returns(T::Boolean) }
      def provides?(ref, name)
        @reach.include?(ref) && @reach.node(ref).body.provides.any? { |contract| contract.name == name }
      end

      # A split plan realizes every root Provides entry in a child, and
      # every sink realizes one. A node closed as not planned is out of
      # the split: it delivers nothing, so its Provides realizes no root
      # entry and nothing is asked of it as a sink.
      sig { params(plan: Plan).void }
      def check_split(plan)
        root = plan.root
        return unless root.body.templated?

        planned = plan.nodes.reject { |node| node.closure == Closure::NotPlanned }
        root_names = root.body.provides.filter_map(&:name)
        children_names = planned.flat_map { |node| node.body.provides.filter_map(&:name) }
        (root_names - children_names).each { |name| failure(root.ref, "Provides `#{name}` is realized by no child") }
        (plan.sinks & planned).select(&:templated?).each do |sink|
          next if sink.body.provides.any? { |contract| root_names.include?(contract.name) }

          failure(sink.ref, "is a sink (no sibling waits on it) whose Provides realizes no root Provides entry")
        end
      end

      # Children route within `Target repos:` when the root declares it,
      # and a repo the plan does not live in is reached through a child
      # there: a plan naming another repo with no node in it is work the
      # driver cannot dispatch — unsplit, not a notice (plans#137). The
      # plan's own repo needs no child: the root is there already.
      sig { params(plan: Plan).void }
      def check_routing(plan)
        repos = plan.root.body.target_repos
        return if repos.empty?

        plan.nodes.reject { |node| repos.include?(node.repo) }.each do |node|
          failure(node.ref, "is routed outside #{plan.ref}'s Target repos (#{repos.join(", ")})")
        end
        (repos - plan.nodes.map(&:repo) - [plan.ref.owner_repo]).each do |repo|
          failure(plan.ref, "Target repos names #{repo}, which no child routes to — split it first")
        end
      end

      # The rules a node answers within its plan: a manual node's command
      # and owner, external edges, a closure with no PR, a leaf that may
      # want a split.
      sig { params(node: Node, plan: Plan).void }
      def check_node(node, plan)
        if node.manual? && node.open?
          failure(node.ref, "is manual and names neither a command nor an observable end state") unless node.body.names_command_or_end_state?
          notice(node.ref, "is manual and has no assignee") if node.assignees.empty?
        end
        node.blocked_by.reject { |blocker| within?(plan, blocker) }.each do |blocker|
          notice(node.ref, "waits on #{blocker} outside #{plan.ref}#{plan_label(blocker)} — an external blocker")
        end
        unridden_edges(node).each do |blocker|
          notice(node.ref, "waits on #{blocker}, which no Consumes entry names — write the entry or drop the edge")
        end
        notice(node.ref, "was closed as completed with no PR — a human did it") if node.closure == Closure::Completed && node.pull_request.nil?
        notice_split_candidate(node) unless node.plan?
      end

      # The edges a node's Consumes entries do not account for — the
      # leftovers of a re-split that dropped a dependency. An entry rides
      # an edge by naming its target, or, ref-less, by matching the
      # target's Provides. A node with no Consumes entry waits by edge on
      # purpose (a release, an integration gate) and is left alone.
      #
      # @param node [Node]
      # @return [Array<IssueRef>]
      sig { params(node: Node).returns(T::Array[IssueRef]) }
      def unridden_edges(node)
        return [] unless node.templated?

        consumptions = node.body.consumes.reject { |consumption| consumption.name.nil? }
        return [] if consumptions.empty?

        node.blocked_by.reject do |blocker|
          consumptions.any? do |consumption|
            consumption.refs.include?(blocker) || (consumption.refs.empty? && provides?(blocker, T.must(consumption.name)))
          end
        end
      end

      # Whether a ref lies in the plan's subtree: one of its nodes, or a
      # node of a sub-plan beneath it, however deep. A sibling's wait on a
      # sub-plan's node is the plan's own order — the one driver schedules
      # that node as any leaf of the tree (plans#139) — not an edge out of
      # the plan.
      #
      # @param plan [Plan]
      # @param ref [IssueRef]
      # @return [Boolean]
      sig { params(plan: Plan, ref: IssueRef).returns(T::Boolean) }
      def within?(plan, ref)
        return true if plan.include?(ref)

        plan.nodes.any? do |node|
          sub_plan = @reach.plans[node.ref]
          sub_plan ? within?(sub_plan, ref) : false
        end
      end

      sig { params(node: Node).void }
      def notice_split_candidate(node)
        return unless node.templated? && node.body.provides.size > 1 && node.body.rollout_names_human_step?

        notice(node.ref, "lists several Provides entries and a human step in its Rollout — it may want a split; one PR is a legitimate answer")
      end

      sig { params(plan: Plan).void }
      def unreadable_children(plan)
        hidden = plan.root.sub_issue_count - plan.nodes.size
        failure(plan.ref, "#{hidden} sub-issue(s) the caller cannot read") if hidden.positive?
      end

      # One failure per cycle among the loaded nodes' edges.
      sig { void }
      def check_cycles
        nodes = @reach.nodes.values
        Topology.new(nodes: nodes, edges: nodes.flat_map(&:edges)).cycles.each do |cycle|
          failure(nil, "blocked_by cycle: #{[*cycle, cycle.first].join(" → ")}")
        end
      end

      # @param blocker [IssueRef]
      # @return [String] " (plan owner/repo#n)" when the blocker's plan is known
      sig { params(blocker: IssueRef).returns(String) }
      def plan_label(blocker)
        return "" unless @reach.include?(blocker)

        parent = @reach.node(blocker).parent
        parent ? " (plan #{parent})" : ""
      end

      sig { params(ref: T.nilable(IssueRef), message: String).void }
      def failure(ref, message)
        @checks << Check.new(level: Check::Level::Failure, ref: ref, message: message)
      end

      sig { params(ref: T.nilable(IssueRef), message: String).void }
      def notice(ref, message)
        @checks << Check.new(level: Check::Level::Notice, ref: ref, message: message)
      end
    end
  end
end

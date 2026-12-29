# typed: false
# frozen_string_literal: true

require "dev/plan"

# A reach, and a derivation over it, as plain values — what "the same
# graph" means when two reads are compared: every node's every fact,
# every plan's root and nodes, what was shown, checked and found
# unreadable, and each node's derived state with its reason.
module ReachFacts
  module_function

  # @param reach [Dev::Plan::Reach]
  # @return [Hash]
  def reach_facts(reach)
    {
      root: reach.root, scope: reach.scope, shown: reach.shown, subtree: reach.subtree.to_a, upstream: reach.upstream.to_a,
      checked: reach.checked, unreadable: reach.unreadable.keys,
      nodes: reach.nodes.transform_values { |node| node_facts(node) },
      plans: reach.plans.transform_values { |plan| [node_facts(plan.root), plan.nodes.map { |node| node_facts(node) }] },
    }
  end

  # @param node [Dev::Plan::Node]
  # @return [Hash]
  def node_facts(node)
    {
      ref: node.ref, title: node.title, body: node.body.text, closure: node.closure, labels: node.labels, assignees: node.assignees,
      blocked_by: node.blocked_by, pull_request: node.pull_request, parent: node.parent, sub_issue_count: node.sub_issue_count,
      author: node.author, updated_at: node.updated_at,
    }
  end

  # @param reach [Dev::Plan::Reach]
  # @return [Hash{Dev::Plan::IssueRef => Array(Dev::Plan::State, String | nil)}] each node's state and reason
  def derived_facts(reach)
    Dev::Plan::Derivation.new(reach: reach).call.transform_values { |derived| [derived.state, derived.reason] }
  end
end

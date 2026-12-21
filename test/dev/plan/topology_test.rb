# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::TopologyTest < Minitest::Test
  def ref(number)
    Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: number)
  end

  def node(number, title: "Node #{number}", blocked_by: [])
    Dev::Plan::Node.new(
      ref: ref(number), title: title, body: Dev::Plan::Body.parse("# #{title}\n", owner_repo: "d3mlabs/dev"),
      blocked_by: blocked_by.map { |n| ref(n) },
    )
  end

  def topology(nodes)
    Dev::Plan::Topology.new(nodes: nodes, edges: nodes.flat_map(&:edges))
  end

  test "depth is the longest blocker chain under a node; order lists by depth then title; the critical path is the longest chain" do
    Given "1 ← 2 ← 4, 1 ← 3, 3 ← 4 (4 waits on 2 and 3)"
    nodes = [node(4, title: "Top", blocked_by: [2, 3]), node(2, title: "Mid b", blocked_by: [1]), node(3, title: "Mid a", blocked_by: [1]), node(1, title: "Base")]
    topo = topology(nodes)

    Expect
    [1, 2, 3, 4].map { |n| topo.depth(ref(n)) } == [0, 1, 1, 2]
    topo.order == [ref(1), ref(3), ref(2), ref(4)]
    topo.critical_path.size == 3
    topo.critical_path.first == ref(1)
    topo.critical_path.last == ref(4)
    topo.cycles == []
  end

  test "an edge to a node outside the set adds no depth: an external blocker is nobody's wave here" do
    Given
    topo = topology([node(1, blocked_by: [99])])

    Expect
    topo.depth(ref(1)) == 0
    topo.critical_path == [ref(1)]
  end

  test "a cycle is reported once; its members are depth 0, a dependent of one counts from there" do
    Given
    topo = topology([node(1, blocked_by: [2]), node(2, blocked_by: [1]), node(3, blocked_by: [1])])

    Expect
    topo.cycles.size == 1
    topo.cycles.first.map(&:number).sort == [1, 2]
    [1, 2, 3].map { |n| topo.depth(ref(n)) } == [0, 0, 1]
  end

  test "no nodes: an empty order and critical path" do
    Given
    topo = topology([])

    Expect
    topo.order == []
    topo.critical_path == []
    topo.cycles == []
  end

  test "an Edge is a value: equal by ends, printed as from → to" do
    Given
    edge = Dev::Plan::Edge.new(from: ref(2), to: ref(1))

    Expect
    edge == Dev::Plan::Edge.new(from: ref(2), to: ref(1))
    edge.hash == Dev::Plan::Edge.new(from: ref(2), to: ref(1)).hash
    edge != Dev::Plan::Edge.new(from: ref(1), to: ref(2))
    edge.to_s == "d3mlabs/dev#2 → d3mlabs/dev#1"
  end
end

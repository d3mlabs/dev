# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::GraphReaderTest < Minitest::Test
  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  def refs(*texts)
    texts.map { |text| ref(text) }
  end

  # The org's shape in the issue: plans#106 splits into sub-plans 95, 104
  # and 105; 105's node ai-flow#252 is what ai-flow#253 (a node of 95)
  # waits on, beside its sibling ai-flow#231. plans#7 is another open plan.
  def org_store
    FakePlanStore.new
      .add("plans#106", title: "Plan the driver")
      .add("plans#95", title: "Carve ai-flow", parent: "plans#106")
      .add("plans#104", title: "The model", parent: "plans#106")
      .add("plans#105", title: "The executor", parent: "plans#106", blocked_by: ["plans#104"])
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
      .add("plans#7", title: "Unrelated plan")
      .add("plans#8", title: "A chore", parent: "plans#7")
  end

  test "the reach of a split plan lists its sub-plans as nodes, every plan beneath loaded" do
    Given
    store = org_store
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#106"))

    Expect
    reach.shown == refs("plans#95", "plans#104", "plans#105")
    reach.root == ref("plans#106")
    reach.scope == "d3mlabs/plans#106"
    reach.checked == refs("plans#106")
    reach.subtree.to_a.sort_by(&:to_s) == refs("ai-flow#231", "ai-flow#252", "ai-flow#253", "plans#104", "plans#105", "plans#106", "plans#95").sort_by(&:to_s)
    reach.plans.keys.sort_by(&:to_s) == refs("plans#105", "plans#106", "plans#95").sort_by(&:to_s)
    !reach.node(ref("plans#104")).sub_plan?
    reach.unreadable == {}
  end

  test "deep lists every leaf under each sub-plan, and checks each sub-plan too (a leaf sub-issue is no plan)" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#106"), deep: true)

    Expect
    reach.shown == refs("plans#95", "ai-flow#231", "ai-flow#253", "plans#104", "plans#105", "ai-flow#252")
    reach.checked == refs("plans#106", "plans#95", "plans#105")
  end

  test "a leaf's reach is the leaf plus its upstream across plans, the external's own plan loaded" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("ai-flow#253"))

    Expect
    reach.shown == refs("ai-flow#253", "ai-flow#231", "ai-flow#252")
    reach.subtree.to_a == refs("ai-flow#253")
    reach.external?(ref("ai-flow#231"))
    reach.external?(ref("ai-flow#252"))
    !reach.external?(ref("ai-flow#253"))
    reach.node(ref("ai-flow#252")).parent == ref("plans#105")
    reach.plans.key?(ref("plans#105"))
    reach.plans.key?(ref("plans#95"))
  end

  test "subtree narrows what is shown, not what is loaded: the external blocker stays a loaded node" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("ai-flow#253"), subtree: true)

    Expect
    reach.shown == refs("ai-flow#253")
    reach.include?(ref("ai-flow#252"))
    reach.include?(ref("ai-flow#231"))
  end

  test "a sub-plan's subtree shows its nodes; a blocker in a sibling plan is loaded, labelled by its plan, never a node of the view" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#95"), subtree: true)

    Expect
    reach.shown == refs("ai-flow#231", "ai-flow#253")
    reach.include?(ref("ai-flow#252"))
    reach.plan_root_of(ref("ai-flow#252")).ref == ref("plans#105")
  end

  test "without subtree, the sub-plan's reach shows the external blocker after its own nodes" do
    Expect
    Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#95")).shown ==
      refs("ai-flow#231", "ai-flow#253", "ai-flow#252")
  end

  test "upstream follows a sub-plan blocker through its nodes: a blocker of one of them is reached too" do
    Given "plans#104 waits on a leaf in another plan"
    store = org_store.add("dev#9", title: "Prereq", parent: "plans#7")
    store.add("plans#104", title: "The model", parent: "plans#106", blocked_by: ["dev#9"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#105"))

    Expect "105's node, then its blocker 104 (a sibling sub-plan), then what 104 waits on"
    reach.shown == refs("ai-flow#252", "plans#104", "dev#9")
    reach.plans.key?(ref("plans#7"))
  end

  test "the reach names its upstream: every ref followed out of the subtree, a sub-plan blocker with its nodes" do
    Given "plans#104 waits on a leaf in another plan"
    store = org_store.add("dev#9", title: "Prereq", parent: "plans#7")
    store.add("plans#104", title: "The model", parent: "plans#106", blocked_by: ["dev#9"])

    Expect "a leaf's upstream is its blockers across plans; a sub-plan's holds the blocker plan, its node and what that waits on"
    Dev::Plan::GraphReader.new(store: store).reach(ref("ai-flow#253")).upstream == refs("ai-flow#231", "ai-flow#252").to_set
    Dev::Plan::GraphReader.new(store: store).reach(ref("plans#105")).upstream == refs("plans#104", "dev#9").to_set
    Dev::Plan::GraphReader.new(store: store).reach(ref("plans#7")).upstream.empty?
    Dev::Plan::GraphReader.new(store: store).reach(ref("plans#105"), subtree: true).upstream == refs("plans#104", "dev#9").to_set
  end

  test "the org graph roots at every open parentless plan of the plans repo, each a node; deep opens them" do
    Given
    reader = Dev::Plan::GraphReader.new(store: org_store)

    When
    flat = reader.org("d3mlabs/plans")
    deep = reader.org("d3mlabs/plans", deep: true)

    Then
    flat.root.nil?
    flat.scope == "d3mlabs/plans"
    flat.shown == refs("plans#106", "plans#7")
    flat.checked == refs("plans#106", "plans#7")
    deep.shown == refs("plans#106", "plans#95", "ai-flow#231", "ai-flow#253", "plans#104", "plans#105", "ai-flow#252", "plans#7", "plans#8")
    deep.checked == refs("plans#106", "plans#95", "plans#105", "plans#7")
  end

  test "a blocker the store cannot read is recorded with its reason, the walk going on" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", blocked_by: ["other/private#3"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))

    Expect
    reach.shown == refs("dev#1")
    reach.unreadable == { ref("other/private#3") => "other/private#3 cannot be read" }
  end

  test "a ref the store cannot read is the reader's refusal" do
    Expect
    error = assert_raises(Dev::Plan::Store::UnreadableError) do
      Dev::Plan::GraphReader.new(store: FakePlanStore.new).reach(ref("dev#404"))
    end
    error.message == "d3mlabs/dev#404 cannot be read"
  end

  test "each plan is fetched once, however many paths lead to it" do
    Given
    store = org_store

    When
    Dev::Plan::GraphReader.new(store: store).reach(ref("plans#106"), deep: true)

    Then
    store.fetched == store.fetched.uniq
  end
end

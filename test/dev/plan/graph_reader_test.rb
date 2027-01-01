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
    !reach.node(ref("plans#104")).plan?
    reach.unreadable == {}
  end

  test "with_node is the reach with one node replaced, in its plan too, the shape otherwise the same; a node the reach never loaded is the typed error (dev#1281)" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#106"), deep: true)
    held = reach.node(ref("ai-flow#252")).with_labels(["held"])

    When
    applied = reach.with_node(held)

    Then "the node and its plan's copy both carry the label; shown, checked, subtree and plans are as they were; the original reach is untouched"
    applied.node(ref("ai-flow#252")).held?
    applied.plans.fetch(ref("plans#105")).node(ref("ai-flow#252")).held?
    !reach.node(ref("ai-flow#252")).held?
    !reach.plans.fetch(ref("plans#105")).node(ref("ai-flow#252")).held?
    [applied.root, applied.shown, applied.checked, applied.subtree, applied.plans.keys] == [reach.root, reach.shown, reach.checked, reach.subtree, reach.plans.keys]
    assert_raises(KeyError) { reach.with_node(FakePlanStore.new.add("dev#99", title: "Elsewhere").fetch(ref("dev#99")).root) }.is_a?(KeyError)
  end

  test "deep lists every leaf under each sub-plan, and checks each sub-plan too (a leaf sub-issue is no plan)" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#106"), deep: true)

    Expect
    reach.shown == refs("plans#95", "ai-flow#231", "ai-flow#253", "plans#104", "plans#105", "ai-flow#252")
    reach.checked == refs("plans#106", "plans#95", "plans#105")
  end

  test "leaves are the loaded nodes that have a pass — every leaf of every plan at any depth, never a plan — in the order asked (plans#139)" do
    Given
    reach = Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#106"))

    Expect "the whole reach's leaves by default (plans#104 has no nodes, so it is one); a given list filtered in its order, a sub-plan among them dropped"
    reach.leaves.sort_by(&:to_s) == refs("ai-flow#231", "ai-flow#252", "ai-flow#253", "plans#104").sort_by(&:to_s)
    reach.leaves(refs("plans#105", "ai-flow#253", "plans#95", "ai-flow#231")) == refs("ai-flow#253", "ai-flow#231")
    reach.leaves(refs("plans#104")) == refs("plans#104")
    reach.leaves([]) == []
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

  # plans#139, *the driver is the assignee* (dev#1295): a node's driver is
  # the driving identity among its assignees, else the nearest loaded
  # ancestor's — the walk `plan_root_of` makes, as far as the reach
  # loaded — else none.
  test "driver_of reads the node's own driving assignee, else its nearest loaded ancestor's, else none — the build user preferred over the humans beside it" do
    Given "the root the build user's beside its owner; plans#104 a developer's; plans#7 nobody's"
    build_user = Dev::Plan::DriverIdentity::BUILD_USER_LOGIN
    store = org_store
      .add("plans#106", title: "Plan the driver", assignees: ["jpduchesne", build_user])
      .add("plans#104", title: "The model", parent: "plans#106", assignees: ["alice"])
      .add("ai-flow#231", title: "Build node", parent: "plans#95", assignees: ["bob", "carol"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#106"), deep: true)
    leaf_reach = Dev::Plan::GraphReader.new(store: store).reach(ref("ai-flow#253"))

    Expect "own first; the build user among several; inherited through a sub-plan; a leaf's reach stops at the plan it loaded"
    reach.driver_of(ref("ai-flow#231")) == Dev::Plan::DriverIdentity.new(login: "bob")
    reach.driver_of(ref("plans#106")) == Dev::Plan::DriverIdentity.new(login: build_user)
    reach.driver_of(ref("plans#104")) == Dev::Plan::DriverIdentity.new(login: "alice")
    reach.driver_of(ref("ai-flow#253")) == Dev::Plan::DriverIdentity.new(login: build_user)
    reach.driver_of(ref("ai-flow#252")) == Dev::Plan::DriverIdentity.new(login: build_user)
    leaf_reach.driver_of(ref("ai-flow#253")).nil?
    leaf_reach.driver_of(ref("ai-flow#231")) == Dev::Plan::DriverIdentity.new(login: "bob")
    Dev::Plan::GraphReader.new(store: store).reach(ref("plans#7")).driver_of(ref("plans#8")).nil?
  end

  test "driver_of on a ref the reach never loaded is the reach's refusal" do
    When
    Dev::Plan::GraphReader.new(store: org_store).reach(ref("plans#7")).driver_of(ref("plans#106"))

    Then
    raises KeyError
  end

  # plans#139, *three roles on a dispatch* (dev#1298): a node's requester
  # is its human assignees — the driver and any machine login set aside
  # — else its plan's up the loaded ancestors, else the ticking event's
  # sender, else the driver; nobody when none of those names a login.
  test "requester_of reads the node's human assignees, else its ancestors', else the sender, else the driver, else none" do
    Given "the root the build user's beside its owner; plans#104 a developer's; ai-flow#231 two humans', the first driving; plans#7 nobody's"
    build_user = Dev::Plan::DriverIdentity::BUILD_USER_LOGIN
    store = org_store
      .add("plans#106", title: "Plan the driver", assignees: ["jpduchesne", build_user])
      .add("plans#104", title: "The model", parent: "plans#106", assignees: ["alice"])
      .add("ai-flow#231", title: "Build node", parent: "plans#95", assignees: ["bob", "carol"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#106"), deep: true)
    leaf_reach = Dev::Plan::GraphReader.new(store: store).reach(ref("ai-flow#253"))
    nobodys = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#7"))

    Expect "the node's humans less its driver; the plan's humans less the build user; a sub-plan's own driver set aside for the plan's human; " \
      "a leaf's reach stops at the plan it loaded: the sender, else nobody"
    reach.requester_of(ref("ai-flow#231")) == requester("carol")
    reach.requester_of(ref("plans#106")) == requester("jpduchesne")
    reach.requester_of(ref("ai-flow#253")) == requester("jpduchesne")
    reach.requester_of(ref("plans#104")) == requester("jpduchesne")
    reach.requester_of(ref("ai-flow#253"), sender: "sam") == requester("jpduchesne")
    leaf_reach.requester_of(ref("ai-flow#253"), sender: "sam") == requester("sam")
    leaf_reach.requester_of(ref("ai-flow#253")).nil?
    leaf_reach.requester_of(ref("ai-flow#231")) == requester("carol")
    nobodys.requester_of(ref("plans#8"), sender: "sam") == requester("sam")
    nobodys.requester_of(ref("plans#8")).nil?
  end

  test "requester_of falls back to the driver when the lineage names no human and no event sent the pass" do
    Given
    build_user = Dev::Plan::DriverIdentity::BUILD_USER_LOGIN
    store = org_store.add("plans#106", title: "Plan the driver", assignees: [build_user])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#106"), deep: true)

    Expect
    reach.requester_of(ref("ai-flow#253")) == requester(build_user)
    reach.requester_of(ref("ai-flow#253"), sender: "sam") == requester("sam")
  end

  def requester(*logins)
    Dev::Plan::Requester.new(logins: logins)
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

  # plans#136: a plan read pays for a page of sub-issues, a leaf read does
  # not. A node its parent's listing counts no sub-issues for is never
  # fetched; a blocker nothing has listed is read as a leaf first, and
  # whole only when that read counts sub-issues; a root is read whole.
  test "a listed leaf is never fetched; a blocker nothing has listed is read as a leaf, then its parent whole (plans#136)" do
    Given "a leaf whose blockers are a listed sibling and a leaf of another plan"
    store = org_store
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("ai-flow#253"))

    Expect "the root and the plans whole; ai-flow#252 as a leaf, its plan plans#105 whole after it; ai-flow#231, listed by plans#95, never"
    store.fetched == refs("ai-flow#253", "plans#95", "plans#105")
    store.leaf_fetched == refs("ai-flow#252")
    reach.node(ref("ai-flow#252")).parent == ref("plans#105")
    reach.plans.fetch(ref("ai-flow#252")).leaf?
    reach.plans.key?(ref("plans#105"))
    reach.shown == refs("ai-flow#253", "ai-flow#231", "ai-flow#252")
  end

  test "a blocker nothing has listed that counts sub-issues is read whole after its leaf read, its nodes the reach's too" do
    Given "ai-flow#253 waits on dev#40, a sub-plan of the unrelated plans#7 nothing has listed"
    store = org_store
      .add("dev#40", title: "Model", parent: "plans#7")
      .add("dev#41", title: "Model detail", parent: "dev#40")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "dev#40"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("ai-flow#253"))

    Expect "the leaf read says it is a plan; the whole read follows, then its parent"
    store.leaf_fetched == refs("dev#40")
    store.fetched == refs("ai-flow#253", "plans#95", "dev#40", "plans#7")
    reach.plans.fetch(ref("dev#40")).nodes.map(&:ref) == refs("dev#41")
    reach.upstream == refs("ai-flow#231", "dev#40", "dev#41").to_set
    reach.shown == refs("ai-flow#253", "ai-flow#231", "dev#40")
  end

  test "a blocker nothing has listed that the store cannot read is recorded from its leaf read, nothing read whole" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", blocked_by: ["other/private#3"])

    When
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))

    Then
    store.leaf_fetched == refs("other/private#3")
    store.fetched == refs("dev#1")
    reach.unreadable == { ref("other/private#3") => "other/private#3 cannot be read" }
  end

  test "lineage is the node's parent chain, node first, each a leaf read; reached_roots is its root and the root of every plan a node of which waits on the chain" do
    Given "the org: ai-flow#252 under plans#105 under plans#106; ai-flow#253 of plans#95 waits on it, and an unrelated plan's node waits on plans#105 itself"
    store = org_store.add("plans#8", title: "A chore", parent: "plans#7", blocked_by: ["plans#105"])
    reader = Dev::Plan::GraphReader.new(store: store)

    When
    lineage = reader.lineage(ref("ai-flow#252"))
    roots = reader.reached_roots(ref("ai-flow#252"))

    Then "the chain is read as leaves, and each reached plan's root is named once, the node's own first"
    lineage.map(&:ref) == refs("ai-flow#252", "plans#105", "plans#106")
    roots == refs("plans#106", "plans#7")
    store.fetched == []
    store.leaf_fetched.first(3) == refs("ai-flow#252", "plans#105", "plans#106")
  end

  test "reached_roots of a node nothing depends on is its own root alone, and a node the store cannot read is the reader's refusal" do
    Given
    reader = Dev::Plan::GraphReader.new(store: org_store)

    Expect
    reader.reached_roots(ref("plans#8")) == refs("plans#7")
    reader.reached_roots(ref("plans#7")) == refs("plans#7")
    assert_raises(Dev::Plan::Store::UnreadableError) { reader.reached_roots(ref("plans#404")) }.message == "d3mlabs/plans#404 cannot be read"
  end

  test "open_roots reads a repo's open, parentless plans as leaves, with the assignees and labels a Reconcile picks by" do
    Given
    store = org_store.add("plans#9", title: "Held plan", labels: ["held"], assignees: ["d3mlabs-buildhost"])

    When
    roots = Dev::Plan::GraphReader.new(store: store).open_roots("d3mlabs/plans")

    Then
    roots.map(&:ref) == refs("plans#106", "plans#7", "plans#9")
    roots.last.held?
    roots.last.assignees == ["d3mlabs-buildhost"]
    store.fetched == []
  end
end

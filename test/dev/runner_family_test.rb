# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/runner_discovery"
require "dev/runner_family"
require "dev/runner_group_contract"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/slot_registration"

transform!(RSpock::AST::Transformation)
class Dev::RunnerFamilyTest < Minitest::Test
  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  PINS = ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2"].freeze
  AGENT = Dev::RunnerRole.declared(
    name: "agent", labels: AGENT_LABELS, group: Dev::RunnerGroupContract.new(name: "ai-flow", workflows: PINS), confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  ORCHESTRATOR = Dev::RunnerRole.declared(
    name: "orchestrator", labels: ["ai-orchestrator"],
    group: Dev::RunnerGroupContract.new(name: "ai-orchestrator", workflows: PINS, visibility: Dev::RunnerGroupContract::ALL),
  )
  DECLARED = { "agent" => AGENT, "orchestrator" => ORCHESTRATOR }.freeze

  # --- a slot's role ------------------------------------------------------------

  test "a listed slot's role is read from its pool and labels among the roles declared at hand — #{labels.inspect} in #{pool} → #{role}" do
    Expect
    slot(name: "box", labels: labels, pool: pool).role(DECLARED).name == role

    Where
    labels              | pool              | role
    AGENT_LABELS        | "ai-flow"         | "agent"
    ["ai-build"]        | "ai-flow"         | "agent"
    AGENT_LABELS        | "Default"         | "agent"
    ["ai-orchestrator"] | "ai-orchestrator" | "orchestrator"
    ["cellbound-3d"]    | "Default"         | "build-host"
    ["ue"]              | "ue-hosted"       | "ue-hosted"
  end

  test "a slot GitHub has lost is told by its record's pool — #{pool} → #{role}" do
    Given
    lost = slot(name: "box", labels: nil, pool: pool)

    Expect
    lost.lost?
    !lost.listed?
    lost.role(DECLARED).name == role

    Where
    pool              | role
    "ai-flow"         | "agent"
    "ai-orchestrator" | "orchestrator"
    "Default"         | "build-host"
    "ue-hosted"       | "ue-hosted"
  end

  test "with no declaration at hand, a slot in a declared role's pool is known by the pool alone" do
    Given
    pooled = slot(name: "box-agent", labels: AGENT_LABELS, pool: "ai-flow").role({})

    Expect
    pooled.pooled?
    pooled.name == "ai-flow"
    pooled.labels == AGENT_LABELS
  end

  test "a slot that keeps its registration record lends the record's job identity to a role known by its pool alone (dev#959)" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: "/Users/me/src/plans", repo: "d3mlabs/plans", org: true, role: "agent", repo_given: false, confined_as: "ai-agent", dev_version: "1.0.0",
    )
    pooled = slot(name: "box-agent", labels: AGENT_LABELS, pool: "ai-flow", registration: registration).role({})

    Expect
    pooled.pooled?
    pooled.confined?
  end

  # plans#95: the declaration says the role is confined; the identity is
  # one name on every host. The slot keeps what its record says, so status
  # can hold it against the rule.
  test "a confined family's user is ai-agent whatever its records say; a slot's record is read as written — #{what}" do
    Given
    registration = recorded_as && Dev::SlotRegistration.new(
      checkout: "/Users/me/src/plans", repo: "d3mlabs/plans", org: true, role: "agent", repo_given: false, confined_as: recorded_as, dev_version: "1.0.0",
    )
    family = Dev::RunnerFamily.of([slot(name: "box-agent", labels: labels, pool: pool, registration: registration)], declared: declared).fetch(0)

    Expect
    family.role.confinement.user == user
    family.slots.fetch(0).confined_as == recorded_as

    Where
    what                                        | labels       | pool      | recorded_as | declared              | user
    "a record naming another user (drift)"      | AGENT_LABELS | "ai-flow" | "builder"   | { "agent" => AGENT }  | "ai-agent"
    "a declared confined role with no record"   | AGENT_LABELS | "ai-flow" | nil         | { "agent" => AGENT }  | "ai-agent"
    "a pooled role known by its record alone"   | AGENT_LABELS | "ai-flow" | "ai-agent"  | {}                    | "ai-agent"
    "an unconfined build host"                  | ["x"]        | "Default" | nil         | {}                    | nil
  end

  test "a family's registration is the first its slots keep; nil when none does" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/plans", org: true, role: "agent", repo_given: false, confined_as: "ai-agent", dev_version: "1.0.0",
    )
    recorded = [slot(name: "box-agent", labels: AGENT_LABELS, pool: "ai-flow"), slot(name: "box-agent-2", labels: AGENT_LABELS, pool: "ai-flow", registration: registration)]
    bare = [slot(name: "box", labels: ["x"])]

    Expect
    Dev::RunnerFamily.of(recorded).fetch(0).registration == registration
    Dev::RunnerFamily.of(bare).fetch(0).registration.nil?
  end

  test "a slot GitHub could not be asked about is neither listed nor lost" do
    Given
    unasked = slot(name: "box", labels: nil, query_error: "network is unreachable")

    Expect
    !unasked.listed?
    !unasked.lost?
    unasked.query_error == "network is unreachable"
  end

  test "a slot's number is its name's suffix, 1 for the bare base — #{name}" do
    Expect
    slot(name: name, labels: ["x"]).number == number

    Where
    name            | number
    "box"           | 1
    "box-2"         | 2
    "box-agent"     | 1
    "box-agent-10"  | 10
  end

  # --- grouping ----------------------------------------------------------------

  test "slots group into one family per (scope, role), roles by name with the build host last, then by scope, slot 1 first within" do
    Given "three roles across two scopes, listed out of order"
    slots = [
      slot(name: "box-agent-2", labels: AGENT_LABELS, scope: "d3mlabs", pool: "ai-flow"),
      slot(name: "box", labels: ["snappy"], scope: "JPDuchesne/snappy"),
      slot(name: "box-orchestrator", labels: ["ai-orchestrator"], scope: "d3mlabs", pool: "ai-orchestrator"),
      slot(name: "box-agent", labels: AGENT_LABELS, scope: "d3mlabs", pool: "ai-flow"),
      slot(name: "box", labels: ["cellbound-3d"], scope: "d3mlabs/cellbound-3d"),
    ]

    When
    families = Dev::RunnerFamily.of(slots, declared: DECLARED)

    Then
    families.map { |family| [family.role.name, family.scope, family.slots.map { |slot| slot.enrollment.name }] } == [
      ["agent", "d3mlabs", ["box-agent", "box-agent-2"]],
      ["orchestrator", "d3mlabs", ["box-orchestrator"]],
      ["build-host", "JPDuchesne/snappy", ["box"]],
      ["build-host", "d3mlabs/cellbound-3d", ["box"]],
    ]
  end

  test "a family's role is its first listed slot's, not a lost slot's" do
    Given "slot 1 lost, slot 2 listed"
    slots = [
      slot(name: "box-agent", labels: nil, pool: "ai-flow"),
      slot(name: "box-agent-2", labels: AGENT_LABELS, pool: "ai-flow"),
    ]

    When
    family = Dev::RunnerFamily.of(slots, declared: DECLARED).fetch(0)

    Then
    family.role == AGENT
    family.first_listed.enrollment.name == "box-agent-2"
  end

  test "a family with no listed slot takes its role from the pool and has no first listed slot" do
    When
    family = Dev::RunnerFamily.of([slot(name: "box-agent", labels: nil, pool: "ai-flow")], declared: DECLARED).fetch(0)

    Then
    family.role == AGENT
    family.first_listed.nil?
    family.query_error.nil?
  end

  test "without declarations, families form by pool: one pooled family per group, the build host last" do
    Given
    slots = [
      slot(name: "box", labels: ["cellbound-3d"], scope: "d3mlabs/cellbound-3d"),
      slot(name: "box-agent", labels: AGENT_LABELS, scope: "d3mlabs", pool: "ai-flow"),
    ]

    When
    families = Dev::RunnerFamily.of(slots)

    Then
    families.map { |family| [family.role.name, family.role.pooled?] } == [["ai-flow", true], ["build-host", false]]
  end

  test "scope: an org family is org-scoped and a repo family's org is the repo's owner" do
    Expect
    Dev::RunnerFamily.of([slot(name: "box", labels: ["x"], scope: "d3mlabs")]).fetch(0).org_scoped?
    Dev::RunnerFamily.of([slot(name: "box", labels: ["x"], scope: "d3mlabs")]).fetch(0).org == "d3mlabs"
    !Dev::RunnerFamily.of([slot(name: "box", labels: ["x"], scope: "d3mlabs/dev")]).fetch(0).org_scoped?
    Dev::RunnerFamily.of([slot(name: "box", labels: ["x"], scope: "d3mlabs/dev")]).fetch(0).org == "d3mlabs"
  end

  test "group: an org family's is the one GitHub lists its slot in, else the role's pool; a repo family has none — #{what}" do
    Given
    member = slot(name: "box-agent", labels: labels, scope: scope, pool: pool, group: github_group && group(github_group))

    Expect
    Dev::RunnerFamily.of([member], declared: DECLARED).fetch(0).group_name == group_name

    Where
    what                                        | labels       | scope                  | pool      | github_group      | group_name
    "the group GitHub has the slot in"          | AGENT_LABELS | "d3mlabs"              | "ai-flow" | "ai-orchestrator" | "ai-orchestrator"
    "listed, the group unread: the role's pool" | AGENT_LABELS | "d3mlabs"              | "ai-flow" | nil               | "ai-flow"
    "lost: the role's pool"                     | nil          | "d3mlabs"              | "ai-flow" | nil               | "ai-flow"
    "a build host at the org: Default"          | ["ue"]       | "d3mlabs"              | "Default" | nil               | "Default"
    "a repo lane"                               | AGENT_LABELS | "d3mlabs/cellbound-3d" | "Default" | nil               | nil
  end

  test "group: slot 1 lost, the group is read from slot 2 — the first GitHub lists — not from the role" do
    Given "slot 2 moved into a group no declaration names; its labels still file it under agent"
    slots = [
      slot(name: "box-agent", labels: nil, pool: "ai-flow"),
      slot(name: "box-agent-2", labels: AGENT_LABELS, pool: "ai-flow", group: group("ai-flow-legacy")),
    ]

    When
    family = Dev::RunnerFamily.of(slots, declared: DECLARED).fetch(0)

    Then
    family.role == AGENT
    family.group_name == "ai-flow-legacy"
  end

  # --- naming (dev#1065) --------------------------------------------------------

  test "naming: a family whose slots are register's series — `<base>[-<n>]` in `<dir>[-<n>]` for 1..N — is named by it" do
    Given "three agent slots as `register --slots 3` makes them, read in any order"
    slots = [
      slot(name: "box-agent-3", labels: AGENT_LABELS, pool: "ai-flow", dir: "/home/runner/actions-runner-agent-3"),
      slot(name: "box-agent", labels: AGENT_LABELS, pool: "ai-flow", dir: "/home/runner/actions-runner-agent"),
      slot(name: "box-agent-2", labels: AGENT_LABELS, pool: "ai-flow", dir: "/home/runner/actions-runner-agent-2"),
    ]

    When
    naming = Dev::RunnerFamily.of(slots, declared: DECLARED).fetch(0).naming

    Then "slot 1's name and dir are the series' stems"
    naming.base == "box-agent"
    naming.dir == "/home/runner/actions-runner-agent"
  end

  test "naming: a family of one slot is a series of one, whatever it is called" do
    Expect
    Dev::RunnerFamily.of([slot(name: "JPSFF", labels: ["snappy"], dir: "/home/runner/actions-runner")]).fetch(0).naming.base == "JPSFF"
  end

  test "naming: a family that departs from register's series is not named by it — #{what}" do
    Given
    slots = [
      slot(name: first_name, labels: ["ai-orchestrator"], pool: "ai-orchestrator", dir: first_dir),
      slot(name: second_name, labels: ["ai-orchestrator"], pool: "ai-orchestrator", dir: second_dir),
    ]

    Expect
    Dev::RunnerFamily.of(slots, declared: DECLARED).fetch(0).naming.nil?

    Where
    what                                   | first_name  | first_dir                             | second_name    | second_dir
    "a --name'd slot"                      | "box-orch"  | "/home/runner/actions-runner-orch"    | "mac1"         | "/home/runner/actions-runner-orch-2"
    "a dir of another stem"                | "box-orch"  | "/home/runner/actions-runner-orch"    | "box-orch-2"   | "/home/runner/actions-runner-orchestrator-2"
    "a gap in the series (slot 1 retired)" | "box-orch-2" | "/home/runner/actions-runner-orch-2" | "box-orch-3"   | "/home/runner/actions-runner-orch-3"
    "names inherited from before slots"    | "box" | "/home/jp/actions-runner" | "box-2" | "/home/runner/actions-runner-agent-2"
  end

  test "a family's query error is the first of its slots'" do
    Given
    slots = [
      slot(name: "box", labels: nil, query_error: "offline"),
      slot(name: "box-2", labels: nil, query_error: "offline"),
    ]

    Expect
    Dev::RunnerFamily.of(slots).fetch(0).query_error == "offline"
  end

  private

  # A slot: an enrollment record and GitHub's answer — a runner carrying
  # `labels`, or nil (lost, or `query_error` when GitHub could not be asked)
  # — and, when read, the `group` GitHub has it in.
  def slot(name:, labels:, scope: "d3mlabs", pool: "Default", query_error: nil, registration: nil, group: nil,
           dir: "/home/runner/actions-runner-#{name}")
    enrollment = Dev::RunnerDiscovery::Enrollment.new(
      dir: dir, scope: scope, name: name, agent_id: 1,
      service_installed: true, display_dir: dir.sub("/home/runner", "~"), owner: "runner", pool: pool,
    )
    runner = labels && Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: labels, status: "online")
    Dev::RunnerFamily::Slot.new(enrollment: enrollment, runner: runner, query_error: query_error, group: group, registration: registration)
  end

  # An org runner group GitHub lists a slot in, by name.
  def group(name)
    Dev::RunnerRegistry::Group.new(id: 7, name: name, visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: false, selected_workflows: [])
  end
end

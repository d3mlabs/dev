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
    Given "a record from before dev kept addresses: a role's name, no address"
    registration = Dev::SlotRegistration.new(
      checkout: "/Users/me/src/plans", repo: "d3mlabs/plans", org: true, role: "reviewer", repo_given: false, confined_as: "ai-agent", dev_version: "1.0.0",
    )
    pooled = slot(name: "box-reviewer", labels: AGENT_LABELS, pool: "ai-flow", registration: registration).role({})

    Expect
    pooled.pooled?
    pooled.confined?
  end

  test "a slot whose record is dev's builtin agent reads as the agent — confined, GitHub's labels, the pool's group — whatever is declared at hand — #{where}" do
    Given "the record `register --role agent --labels …` writes: the builtin's name, no address"
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/dev", org: org, role: "agent", repo_given: !org, confined_as: "ai-agent", dev_version: "1.0.0",
    )
    role = slot(name: "box-agent", labels: ["ai-build"], pool: pool, registration: registration).role(DECLARED)

    Expect
    role.agent?
    role.builtin?
    !role.pooled?
    !role.declared?
    role.name == "agent"
    role.labels == ["ai-build"]
    role.confined?
    role.group&.name == group

    Where
    where              | org   | pool      | group
    "in an org group"  | true  | "agents"  | "agents"
    "at a repo"        | false | "Default" | nil
  end

  # plans#95: the declaration says the role is confined; the identity is
  # one name on every host. The slot keeps what its record says, so status
  # can hold it against the rule.
  test "a confined family's user is ai-agent whatever its records say; a slot's record is read as written — #{what}" do
    Given
    registration = recorded_as && Dev::SlotRegistration.new(
      checkout: "/Users/me/src/plans", repo: "d3mlabs/plans", org: true, role: "reviewer", repo_given: false, confined_as: recorded_as, dev_version: "1.0.0",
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
      checkout: nil, repo: "d3mlabs/plans", org: true, role: "reviewer", repo_given: false, confined_as: "ai-agent", dev_version: "1.0.0",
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

  test "slots group into one family per (scope, group, role), roles by name with the build host last, then by scope, slot 1 first within" do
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

  test "group: a slot GitHub lists in another group than its siblings is another family — the id names where the slots are (dev#1068)" do
    Given "slot 1 lost (its record in ai-flow), slot 2 moved into a group no declaration names; the labels file both under agent"
    slots = [
      slot(name: "box-agent", labels: nil, pool: "ai-flow"),
      slot(name: "box-agent-2", labels: AGENT_LABELS, pool: "ai-flow", group: group("ai-flow-legacy")),
    ]

    When
    families = Dev::RunnerFamily.of(slots, declared: DECLARED)

    Then "two families of the agent role, one per group, the declared one's slots in their group and the other's not"
    families.map { |family| [family.id.to_s, family.slots.map { |slot| slot.enrollment.name }, family.in_declared_group?] } == [
      ["d3mlabs:ai-flow:agent", ["box-agent"], true],
      ["d3mlabs:ai-flow-legacy:agent", ["box-agent-2"], false],
    ]
    families.all? { |family| family.role == AGENT }
  end

  # --- ids ---------------------------------------------------------------------

  test "a family's id is <scope>[:<group>]:<role>, a slot's the family's with the slot's ordinal — #{what}" do
    Given
    members = names.map { |name| slot(name: name, labels: labels, scope: scope, pool: pool) }

    When
    family = Dev::RunnerFamily.of(members, declared: DECLARED).fetch(0)

    Then
    family.id == Dev::RunnerFamily::Id.parse(id)
    family.id.to_s == id
    family.slots.map { |slot| family.slot_id(slot).to_s } == slot_ids

    Where
    what                                   | names                          | labels       | scope                  | pool      | id                             | slot_ids
    "an org family of two slots"           | ["box-agent-2", "box-agent"]   | AGENT_LABELS | "d3mlabs"              | "ai-flow" | "d3mlabs:ai-flow:agent"        | ["d3mlabs:ai-flow:agent:1", "d3mlabs:ai-flow:agent:2"]
    "a build host at the org, in Default"  | ["box"]                        | ["ue"]       | "d3mlabs"              | "Default" | "d3mlabs:Default:build-host"   | ["d3mlabs:Default:build-host:1"]
    "a repo lane: no group segment"        | ["box"]                        | AGENT_LABELS | "d3mlabs/cellbound-3d" | "Default" | "d3mlabs/cellbound-3d:agent"   | ["d3mlabs/cellbound-3d:agent:1"]
    "a repo build host"                    | ["box", "box-3"]               | ["snappy"]   | "JPDuchesne/snappy"    | "Default" | "JPDuchesne/snappy:build-host" | ["JPDuchesne/snappy:build-host:1", "JPDuchesne/snappy:build-host:3"]
  end

  test "in_declared_group? — #{what}" do
    Given
    member = slot(name: "box-agent", labels: labels, scope: scope, pool: pool, group: github_group && group(github_group))

    Expect
    Dev::RunnerFamily.of([member], declared: declared).fetch(0).in_declared_group? == answer

    Where
    what                                                      | labels       | scope                  | pool      | github_group | declared | answer
    "in the group the role declares"                          | AGENT_LABELS | "d3mlabs"              | "ai-flow" | "ai-flow"    | DECLARED | true
    "GitHub holds the slot in Default: not yet placed"        | AGENT_LABELS | "d3mlabs"              | "Default" | "Default"    | DECLARED | false
    "a repo lane has no group to sit in"                      | AGENT_LABELS | "d3mlabs/cellbound-3d" | "Default" | nil          | DECLARED | true
    "a build host declares no group"                          | ["ue"]       | "d3mlabs"              | "Default" | "Default"    | DECLARED | true
    "a role known by its pool alone declares none"            | AGENT_LABELS | "d3mlabs"              | "ai-flow" | "ai-flow"    | {}       | true
  end

  test "two human pools in two groups are two families, one per group, whatever their labels; one group's slots are one family (dev#1068)" do
    Given "ue labels in ue-hosted and in builders, gpu labels in ue-hosted too"
    slots = [
      slot(name: "box-ue", labels: ["ue"], pool: "ue-hosted"),
      slot(name: "box-ue-2", labels: ["gpu"], pool: "ue-hosted"),
      slot(name: "box-builder", labels: ["ue"], pool: "builders"),
    ]

    When
    families = Dev::RunnerFamily.of(slots)

    Then
    families.map { |family| [family.id.to_s, family.slots.map { |slot| slot.enrollment.name }] } == [
      ["d3mlabs:builders:builders", ["box-builder"]],
      ["d3mlabs:ue-hosted:ue-hosted", ["box-ue", "box-ue-2"]],
    ]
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

  # --- the declaration then and now (dev#1069) --------------------------------

  # ai-flow's agent role as its 1.2.6 release declares it — bound at that
  # version — beside slots registered against 1.2.4.
  AGENT_AT_1_2_6 = Dev::RunnerRole.declared(
    name: "agent", labels: AGENT_LABELS, group: Dev::RunnerGroupContract.new(name: "ai-flow", workflows: PINS),
    confinement: Dev::RunnerRole::Confinement::CONFINED, address: Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent"), version: "1.2.6",
  )

  test "declaration drift names the record's version against the role's and what the slots are behind by — #{what}" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "d3mlabs/ai-flow:agent", repo_given: false, confined_as: confined_as, dev_version: "1.0.0",
      role_address: Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent"), role_ref: "v1", role_version: registered_at,
    )
    member = slot(name: "box-agent", labels: labels, pool: pool, group: group(pool), registration: registration)
    family = Dev::RunnerFamily.of([member], declared: { "agent" => AGENT_AT_1_2_6 }).fetch(0)

    When
    drift = family.declaration_drift

    Then
    drift == Dev::RunnerFamily::DeclarationDrift.new(registered_at: registered_at, now: "1.2.6", changes: changes)
    drift.unchanged? == changes.empty?
    drift.to_s == text

    Where
    what                                        | registered_at | labels                       | pool      | confined_as | changes                                                             | text
    "the slots match the declaration"           | "1.2.4"       | AGENT_LABELS                 | "ai-flow" | "ai-agent"  | []                                                                  | "registered at 1.2.4, series now 1.2.6, declaration unchanged"
    "a label the release added"                 | "1.2.4"       | AGENT_LABELS - ["ai-learn"]  | "ai-flow" | "ai-agent"  | ["label ai-learn added"]                                            | "registered at 1.2.4, series now 1.2.6: label ai-learn added"
    "a label the release dropped"               | "1.2.4"       | AGENT_LABELS + ["ai-review"] | "ai-flow" | "ai-agent"  | ["label ai-review removed"]                                         | "registered at 1.2.4, series now 1.2.6: label ai-review removed"
    "the slots GitHub has lost: labels unread"  | "1.2.4"       | nil                          | "ai-flow" | "ai-agent"  | []                                                                  | "registered at 1.2.4, series now 1.2.6, declaration unchanged"
    "the group the release named"               | "1.2.4"       | AGENT_LABELS                 | "Default" | "ai-agent"  | ["group `ai-flow` now, slots in `Default`"]                         | "registered at 1.2.4, series now 1.2.6: group `ai-flow` now, slots in `Default`"
    "confinement the release added"             | "1.2.4"       | AGENT_LABELS                 | "ai-flow" | nil         | ["now confined (as ai-agent)"]                                      | "registered at 1.2.4, series now 1.2.6: now confined (as ai-agent)"
    "several at once, labels first"             | "1.2.4"       | AGENT_LABELS - ["ai-learn"]  | "Default" | "ai-agent"  | ["label ai-learn added", "group `ai-flow` now, slots in `Default`"] | "registered at 1.2.4, series now 1.2.6: label ai-learn added, group `ai-flow` now, slots in `Default`"
    "a record from before the version was kept" | nil           | AGENT_LABELS                 | "ai-flow" | "ai-agent"  | []                                                                  | "registered at an unrecorded version, series now 1.2.6, declaration unchanged"
  end

  test "declaration drift reads a role the release no longer confines, and a role bound to a project keeping no VERSION, as what they are" do
    Given "an unconfined, unversioned farm declaration; a record that named a confined identity"
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu]).bind(repo: "d3mlabs/cellbound-3d", version: nil)
    registration = Dev::SlotRegistration.new(
      checkout: "/Users/me/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "ue-farm", repo_given: false, confined_as: "ai-agent",
      dev_version: "1.0.0", role_address: Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm"), role_version: "3.1.0",
    )
    member = slot(name: "mac-ue-farm", labels: %w[ue gpu], scope: "d3mlabs/cellbound-3d", registration: registration)

    When
    drift = Dev::RunnerFamily.of([member], declared: { "ue-farm" => farm }).fetch(0).declaration_drift

    Then
    drift == Dev::RunnerFamily::DeclarationDrift.new(registered_at: "3.1.0", now: nil, changes: ["no longer confined"])
    drift.to_s == "registered at 3.1.0, series now unversioned: no longer confined"
  end

  test "a family whose slots keep no record has no declaration drift: nothing says what it was registered against" do
    Expect
    Dev::RunnerFamily.of([slot(name: "box-agent", labels: AGENT_LABELS, pool: "ai-flow")], declared: DECLARED).fetch(0).declaration_drift.nil?
  end

  private

  # A slot: an enrollment record and GitHub's answer — a runner carrying
  # `labels`, or nil (lost, or `query_error` when GitHub could not be asked)
  # — and, when read, the `group` GitHub has it in.
  def slot(name:, labels:, scope: "d3mlabs", pool: "Default", query_error: nil, registration: nil, group: nil)
    enrollment = Dev::RunnerDiscovery::Enrollment.new(
      dir: "/home/runner/actions-runner-#{name}", scope: scope, name: name, agent_id: 1,
      service_installed: true, display_dir: "~/actions-runner-#{name}", owner: "runner", pool: pool,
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

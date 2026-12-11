# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::RunnerRoleTest < Minitest::Test
  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  # The same set as GitHub may list it: order is not identity.
  SHUFFLED_LABELS = AGENT_LABELS.reverse.freeze
  PINS = %w[
    d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2
    d3mlabs/ai-flow/.github/workflows/origin-firing.yml@refs/tags/v2
  ].freeze
  AGENT_GROUP = Dev::RunnerGroupContract.new(name: "ai-flow", workflows: PINS)
  OPEN_GROUP = Dev::RunnerGroupContract.new(name: "ai-orchestrator", workflows: PINS, visibility: Dev::RunnerGroupContract::ALL)

  # A role as ai-flow's dev.yml would declare it, bound to its repo.
  AGENT = Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, job_identity: "ai-agent")
  ORCHESTRATOR = Dev::RunnerRole.declared(name: "orchestrator", labels: ["ai-orchestrator"], group: OPEN_GROUP)
  FARM = Dev::RunnerRole.declared(name: "ue-farm", labels: %w[ue gpu])

  # --- the build host -------------------------------------------------------

  test "a build host carries the labels it is given, no group, no job identity, and is not org-scoped by itself" do
    Given
    role = Dev::RunnerRole.build_host(labels: ["cellbound-3d"])

    Expect
    role.name == "build-host"
    role.labels == ["cellbound-3d"]
    role.group.nil?
    role.job_identity.nil?
    role.build_host?
    !role.declared?
    !role.org_scoped?
    role.pool_name == "Default"
  end

  test "a build host in a human's group names that group as its pool but owns no pin" do
    Given
    role = Dev::RunnerRole.build_host(labels: ["ue-engine"], group: Dev::RunnerGroupContract.new(name: "ue-hosted"))

    Expect
    role.pool_name == "ue-hosted"
    !role.org_scoped?
  end

  # --- declared roles ----------------------------------------------------------

  test "a declared role with a pinned group and a job identity is org-scoped and named for its group's pool" do
    Expect
    AGENT.name == "agent"
    AGENT.labels == AGENT_LABELS
    AGENT.group == AGENT_GROUP
    AGENT.job_identity == "ai-agent"
    AGENT.declared?
    !AGENT.build_host?
    AGENT.org_scoped?
    AGENT.pool_name == "ai-flow"
  end

  test "a declared role without a group is its repo's: no pool, no job identity, never org-scoped" do
    Expect
    FARM.name == "ue-farm"
    FARM.labels == %w[ue gpu]
    FARM.declared?
    !FARM.org_scoped?
    FARM.group.nil?
    FARM.job_identity.nil?
    FARM.pool_name == "Default"
  end

  test "a declared role may not take the builtin's name, declare no labels, or sit in an unpinned group" do
    Expect
    assert_raises(Dev::RunnerRole::DeclarationError) { Dev::RunnerRole.declared(name: "build-host", labels: ["x"]) }.is_a?(StandardError)
    assert_raises(Dev::RunnerRole::DeclarationError) { Dev::RunnerRole.declared(name: "farm", labels: []) }.is_a?(StandardError)
    assert_raises(Dev::RunnerRole::DeclarationError) do
      Dev::RunnerRole.declared(name: "farm", labels: ["ue"], group: Dev::RunnerGroupContract.new(name: "ue-hosted"))
    end.message.include?("pins no workflows")
  end

  # --- a declaration bound to its project ------------------------------------

  test "a declaration binds its workflow paths to the project's repo at its series tag, v<major>" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(
      name: "agent",
      labels: AGENT_LABELS,
      group: "ai-flow",
      workflows: %w[.github/workflows/ai-commands.yml .github/workflows/origin-firing.yml],
      job_identity: "ai-agent",
    )

    When
    role = declaration.bind(repo: "d3mlabs/ai-flow", version: "2.4.1")

    Then
    role == AGENT
    role.group.workflows == PINS
    role.group.visibility == "selected"
  end

  test "a declaration's group visibility is carried into the bound group" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(
      name: "orchestrator",
      labels: ["ai-orchestrator"],
      group: "ai-orchestrator",
      visibility: "all",
      workflows: %w[.github/workflows/ai-commands.yml .github/workflows/origin-firing.yml],
    )

    Expect
    declaration.bind(repo: "d3mlabs/ai-flow", version: "2.0.0") == ORCHESTRATOR
  end

  test "a declaration without workflows binds to a role in no group, whatever the version — nothing to pin" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])

    Expect
    declaration.bind(repo: "d3mlabs/cellbound-3d", version: nil) == FARM
    declaration.bind(repo: "d3mlabs/cellbound-3d", version: "not-a-version") == FARM
  end

  test "a declaration pinning workflows refuses a project with #{description}" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(name: "agent", labels: ["ai-build"], group: "ai-flow", workflows: [".github/workflows/x.yml"])

    When
    error = assert_raises(Dev::RunnerRole::DeclarationError) { declaration.bind(repo: "d3mlabs/ai-flow", version: version) }

    Then
    error.message.include?(fragment)

    Where
    description          | version   | fragment
    "no VERSION"         | nil       | "keeps no VERSION"
    "a pre-release"      | "2.0.0rc" | "is not major.minor.patch"
  end

  # --- a reference to another project's declaration (dev#701) ------------------

  AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent",
    labels: AGENT_LABELS,
    group: "ai-flow",
    workflows: %w[.github/workflows/ai-commands.yml .github/workflows/origin-firing.yml],
    job_identity: "ai-agent",
  )
  AI_FLOW_PIN = Dev::Deps::Dependency.new(
    name: "ai-flow", integration: :gh, group: :app, version: "2.4.1", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" },
  )
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")

  test "a reference names the role and the project that declares it, and is a value" do
    Expect
    AGENT_REFERENCE.name == "agent"
    AGENT_REFERENCE.declaring_repo == "d3mlabs/ai-flow"
    AGENT_REFERENCE == Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")
    AGENT_REFERENCE != Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/dev")
    AGENT_REFERENCE != Dev::RunnerRole::Reference.new(name: "orchestrator", declaring_repo: "d3mlabs/ai-flow")
  end

  test "a reference refuses a declaring repo that is not an owner/repo: #{repo.inspect}" do
    When
    Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: repo)

    Then
    raises Dev::EnrolledRunner::MalformedRepoError

    Where
    repo                                 | _
    "ai-flow"                            | nil
    "d3mlabs/ai-flow/extra"              | nil
    ""                                   | nil
    "https://github.com/d3mlabs/ai-flow" | nil
  end

  test "a reference's pin is the lock's gh pin for the declaring repo, however the repo is cased" do
    Given "a lock with other pins around it"
    other_gh = Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "5.8", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })
    brew = Dev::Deps::Dependency.new(name: "ai-flow", integration: :brew, group: :app, version: "9", hash: nil, metadata: {})
    upper = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "D3MLabs/AI-Flow")

    Expect
    AGENT_REFERENCE.pin([other_gh, brew, AI_FLOW_PIN]) == AI_FLOW_PIN
    upper.pin([AI_FLOW_PIN]) == AI_FLOW_PIN
  end

  test "a reference whose declaring repo the lock pins nothing from is refused with the reason: no version to read it at" do
    Given "a lock pinning the repo through brew, not gh, and another gh repo"
    brew = Dev::Deps::Dependency.new(name: "ai-flow", integration: :brew, group: :app, version: "9", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" })
    other_gh = Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "5.8", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })

    When
    error = assert_raises(Dev::RunnerRole::Reference::NotDependedOnError) { AGENT_REFERENCE.pin([brew, other_gh]) }

    Then
    error.message.include?("runner role 'agent' is referenced from d3mlabs/ai-flow")
    error.message.include?("lock pins nothing from it")
    error.message.include?("gh \"d3mlabs/ai-flow\"")
  end

  test "a declaration as referenced is the shape a lane borrows at repo scope: labels and job identity, no group" do
    When
    role = AGENT_DECLARATION.as_referenced

    Then
    role.referenced?
    !role.declared?
    !role.build_host?
    !role.pooled?
    role.name == "agent"
    role.labels == AGENT_LABELS
    role.job_identity == "ai-agent"
    role.group.nil?
    !role.org_scoped?
    role.pool_name == "Default"
    role.slot_base("JPSFF") == "JPSFF-agent"
    role.dir_suffix == "agent"
    role == AGENT_DECLARATION.as_referenced
    role != AGENT_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1").at_repo_scope
  end

  test "a referenced role at hand claims the repo-scoped slot its labels name, as a declared one does" do
    Given
    referenced = AGENT_DECLARATION.as_referenced

    Expect
    Dev::RunnerRole.for_slot(pool: "Default", labels: SHUFFLED_LABELS, declared: { "agent" => referenced }) == referenced
    Dev::RunnerRole.for_slot(pool: "Default", labels: ["ai-build"], declared: { "agent" => referenced }) == referenced
    Dev::RunnerRole.for_slot(pool: "Default", labels: ["gpu"], declared: { "agent" => referenced }) == Dev::RunnerRole.build_host(labels: ["gpu"])
  end

  # --- the role a slot plays ---------------------------------------------------

  test "for a slot: #{description}" do
    Expect
    Dev::RunnerRole.for_slot(pool: pool, labels: labels, declared: declared) == expected

    Where
    description                                               | pool              | labels              | declared             | expected
    "a declared role's pool names the role"                   | "ai-flow"         | ["ai-build"]        | { "agent" => AGENT } | AGENT
    "a lost slot in a declared role's pool is still its"      | "ai-flow"         | nil                 | { "agent" => AGENT } | AGENT
    "a declared role at its repo is known by its labels"      | "Default"         | AGENT_LABELS        | { "agent" => AGENT } | AGENT
    "labels in another order still name the role"             | "Default"         | SHUFFLED_LABELS     | { "agent" => AGENT } | AGENT
    "a slot sharing a label with a role is its (drift shows)" | "Default"         | %w[ai-build gpu]    | { "agent" => AGENT } | AGENT
    "labels no declared role claims are a build host's"       | "Default"         | ["gpu"]             | { "agent" => AGENT } | Dev::RunnerRole.build_host(labels: ["gpu"])
    "Default with nothing declared is a build host"           | "Default"         | ["cellbound-3d"]    | {}                   | Dev::RunnerRole.build_host(labels: ["cellbound-3d"])
    "a lost build host has no labels left"                    | "Default"         | nil                 | {}                   | Dev::RunnerRole.build_host(labels: [])
    "a pool no declaration names is a pooled role"            | "ai-orchestrator" | ["ai-orchestrator"] | { "agent" => AGENT } | Dev::RunnerRole.pooled(pool: "ai-orchestrator", labels: ["ai-orchestrator"])
    "a lost slot in an unknown pool is pooled without labels" | "ue-hosted"       | nil                 | {}                   | Dev::RunnerRole.pooled(pool: "ue-hosted", labels: [])
  end

  # GitHub's group and the record's pool answer different questions: the
  # group a declared role is matched by is the one GitHub has the slot in
  # now (register moves slots after config.sh; the record keeps the old
  # name), while "registered into no group" — a build host — is the
  # record's to say, wherever a human has moved the slot since.
  test "for a slot GitHub has in one group and the record in another: #{description}" do
    Expect
    Dev::RunnerRole.for_slot(pool: pool, labels: labels, declared: declared, registered: registered) == expected

    Where
    description                                                          | pool              | registered | labels              | declared | expected
    "the group GitHub has it in names the role, not the stale record"    | "ai-orchestrator" | "ai-flow"  | ["ai-orchestrator"] | { "agent" => AGENT, "orchestrator" => ORCHESTRATOR } | ORCHESTRATOR
    "a build host moved into a human's group is a build host still"      | "ue-hosted"       | "Default"  | ["ue-engine"]       | { "agent" => AGENT } | Dev::RunnerRole.build_host(labels: ["ue-engine"])
    "a slot dev registered into an undeclared group is pooled" | "ue-hosted" | "ue-hosted" | ["ue-engine"] | { "agent" => AGENT } | Dev::RunnerRole.pooled(pool: "ue-hosted", labels: ["ue-engine"])
  end

  # dev#959: a slot's record keeps the job identity its role was registered
  # with; a role known by its pool alone, or a build host, carries it so the
  # identity's facts are inspected where the declaration is not at hand.
  test "for a slot whose record names a job identity, a role no declaration names carries it — #{description}" do
    Expect
    Dev::RunnerRole.for_slot(pool: pool, labels: labels, declared: declared, job_identity: "ai-agent") == expected
    expected.job_identity == "ai-agent"

    Where
    description                                   | pool      | labels       | declared             | expected
    "a pooled role"                               | "ai-flow" | AGENT_LABELS | {}                   | Dev::RunnerRole.pooled(pool: "ai-flow", labels: AGENT_LABELS, job_identity: "ai-agent")
    "a build host (a declared role at its repo)"  | "Default" | AGENT_LABELS | {}                   | Dev::RunnerRole.build_host(labels: AGENT_LABELS, job_identity: "ai-agent")
  end

  test "a declaration at hand outranks the record's job identity: the declared role is the slot's, identity and all" do
    Expect
    Dev::RunnerRole.for_slot(pool: "ai-flow", labels: AGENT_LABELS, declared: { "agent" => AGENT }, job_identity: "someone-else") == AGENT
  end

  test "a pooled role is named for its pool, sits in an unpinned group, and judges nothing" do
    Given
    role = Dev::RunnerRole.pooled(pool: "ai-orchestrator", labels: ["ai-orchestrator"])

    Expect
    role.pooled?
    role.name == "ai-orchestrator"
    role.pool_name == "ai-orchestrator"
    !role.org_scoped?
    role.job_identity.nil?
  end

  # --- naming --------------------------------------------------------------

  test "slot base: a declared role is <host>-<role>; a build host is the host alone — #{role.name}" do
    Expect
    role.slot_base("JPSFF") == base

    Where
    role                                                | base
    AGENT                                               | "JPSFF-agent"
    ORCHESTRATOR                                        | "JPSFF-orchestrator"
    FARM                                                | "JPSFF-ue-farm"
    Dev::RunnerRole.build_host(labels: ["cellbound-3d"]) | "JPSFF"
  end

  test "dir suffix: the role's name, or for a build host its first label sanitized — a path, never identity" do
    Expect
    AGENT.dir_suffix == "agent"
    FARM.dir_suffix == "ue-farm"
    Dev::RunnerRole.build_host(labels: ["ue 5.8/editor", "macos"]).dir_suffix == "ue-5.8-editor"
    Dev::RunnerRole.build_host(labels: ["cellbound-3d"]).dir_suffix == "cellbound-3d"
    Dev::RunnerRole.build_host(labels: []).dir_suffix == "default"
  end

  # --- family membership: what a role claims --------------------------------

  test "#{role.name} claims a runner advertising #{labels.inspect}: #{claims}" do
    Expect
    role.claims?(labels) == claims

    Where
    role                                           | labels                          | claims
    AGENT                                          | AGENT_LABELS                    | true
    AGENT                                          | ["ai-ask"]                      | true
    AGENT                                          | ["cellbound3d"]                 | false
    AGENT                                          | ["ai-orchestrator"]             | false
    AGENT                                          | ["ai-build", "ai-orchestrator"] | true
    ORCHESTRATOR                                   | ["ai-orchestrator"]             | true
    ORCHESTRATOR                                   | ["ai-build"]                    | false
    Dev::RunnerRole.build_host(labels: ["snappy"]) | ["snappy"]                      | true
    Dev::RunnerRole.build_host(labels: ["snappy"]) | ["ai-build"]                    | false
    FARM                                           | ["ai-orchestrator"]             | false
  end

  # --- reach: who may land a job on a slot of this role ----------------------

  test "a selected-group role's expected reach at its org is the target repo, through the pinned workflows, on its labels" do
    Given
    target = Dev::Reach::Target.new(repo: "d3mlabs/snappy", public: false, org_scoped: true)

    When
    reach = AGENT.expected_reach(target)

    Then
    reach.repos == Set["d3mlabs/snappy"]
    reach.workflows == Set.new(PINS)
    reach.labels == Set.new(AGENT_LABELS)
    reach.pinned?
  end

  test "an open-group role's expected reach is every repo, through the pinned workflows" do
    When
    reach = ORCHESTRATOR.expected_reach(Dev::Reach::Target.new(repo: "d3mlabs/snappy", public: true, org_scoped: true))

    Then
    reach.repos == Dev::Reach::ALL
    reach.workflows == Set.new(PINS)
    reach.pinned?
  end

  test "a build host's expected reach is its repo through any workflow — the one gate that cannot drift, since there is no group" do
    When
    reach = Dev::RunnerRole.build_host(labels: ["snappy"]).expected_reach(Dev::Reach::Target.new(repo: "d3mlabs/snappy", public: false, org_scoped: false))

    Then
    reach.repos == Set["d3mlabs/snappy"]
    reach.workflows == Dev::Reach::ANY
    !reach.pinned?
  end

  test "a grouped role registered at a private repo reaches that repo through any workflow: scope fixes the first clause, the role keeps its labels" do
    Given
    target = Dev::Reach::Target.new(repo: "d3mlabs/cellbound-3d", public: false, org_scoped: false)

    When
    reach = AGENT.expected_reach(target)

    Then
    reach.repos == Set["d3mlabs/cellbound-3d"]
    reach.workflows == Dev::Reach::ANY
    reach.labels == Set.new(AGENT_LABELS)
    !reach.pinned?
  end

  test "a grouped role registered at a public repo is refused like a build host: no group pins what may land on it" do
    When
    error = assert_raises(Dev::Reach::ExposedError) { AGENT.expected_reach(Dev::Reach::Target.new(repo: "d3mlabs/dev", public: true, org_scoped: false)) }

    Then
    error.message.include?("d3mlabs/dev is public and its agent runners")
  end

  test "a build host for a public repo is refused: any workflow could land on it, and the message says so" do
    Given
    role = Dev::RunnerRole.build_host(labels: ["snappy"])

    When
    error = assert_raises(Dev::Reach::ExposedError) { role.expected_reach(Dev::Reach::Target.new(repo: "d3mlabs/dev", public: true, org_scoped: false)) }

    Then
    error.message.include?("d3mlabs/dev is public")
    error.message.include?("YAML could land on this host")
  end

  # --- identity ---------------------------------------------------------------

  test "two roles are equal when their name, labels, group, job identity and kind are" do
    Expect
    AGENT == Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, job_identity: "ai-agent")
    AGENT != Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP)
    Dev::RunnerRole.build_host(labels: ["x"]) != Dev::RunnerRole.pooled(pool: "Default", labels: ["x"])
  end
end

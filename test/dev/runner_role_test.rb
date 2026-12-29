# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency"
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
  # The group as the fleet's plan pins it (the pools file's `workflows:`),
  # and as a dev.yml `group:` names it — unpinned, the pins the fleet's.
  AGENT_GROUP = Dev::RunnerGroupContract.new(name: "ai-flow", workflows: PINS)
  UNPINNED_AGENT_GROUP = Dev::RunnerGroupContract.new(name: "ai-flow")
  OPEN_GROUP = Dev::RunnerGroupContract.new(name: "ai-orchestrator", workflows: PINS, visibility: Dev::RunnerGroupContract::ALL)
  CONFINED = Dev::RunnerRole::Confinement::CONFINED

  # A role as the fleet's plan places it in its pinned group, bound to
  # its repo — the address a bound declaration carries (plans#95) names
  # where, the version (dev#1069) at which.
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  AGENT = Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, confinement: CONFINED, address: AGENT_ADDRESS, version: "2.4.1")
  # The same role as ai-flow's dev.yml declares it, still carrying `group:`.
  AGENT_IN_UNPINNED_GROUP = Dev::RunnerRole.declared(
    name: "agent", labels: AGENT_LABELS, group: UNPINNED_AGENT_GROUP, confinement: CONFINED, address: AGENT_ADDRESS, version: "2.4.1",
  )
  ORCHESTRATOR = Dev::RunnerRole.declared(
    name: "orchestrator", labels: ["ai-orchestrator"], group: OPEN_GROUP, address: Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:orchestrator"),
    version: "2.0.0",
  )
  FARM = Dev::RunnerRole.declared(name: "ue-farm", labels: %w[ue gpu], address: Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm"))

  # --- the build host -------------------------------------------------------

  test "a build host carries the labels it is given, no group, no confinement, and is not org-scoped by itself" do
    Given
    role = Dev::RunnerRole.build_host(labels: ["cellbound-3d"])

    Expect
    role.name == "build-host"
    role.labels == ["cellbound-3d"]
    role.group.nil?
    !role.confined?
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

  # --- the agent (dev#1217) ----------------------------------------------------

  test "the agent is dev's second builtin: confined, the labels it is given, the pool's group or none, declared nowhere" do
    Given
    role = Dev::RunnerRole.agent(labels: %w[ai-build ai-ask])

    Expect
    role.name == "agent"
    role.labels == %w[ai-build ai-ask]
    role.group.nil?
    role.confined?
    role.confinement == CONFINED
    role.agent?
    role.builtin?
    !role.build_host?
    !role.declared?
    !role.pooled?
    !role.org_scoped?
    role.pool_name == "Default"
    role.address.nil?
    role.placement_notice.nil?
    Dev::RunnerRole.agent(labels: ["ai-build"], group: Dev::RunnerGroupContract.new(name: "agents")).pool_name == "agents"
  end

  test "the builtins are named: #{name} with labels is #{what}, and a name that is no builtin is refused naming both" do
    Expect
    Dev::RunnerRole.builtin(name: name, labels: ["x"], group: nil) == expected
    Dev::RunnerRole::BUILTIN_NAMES == %w[build-host agent]
    assert_raises(Dev::RunnerRole::NotBuiltinError) { Dev::RunnerRole.builtin(name: "reviewer", labels: ["x"]) }
      .message == "runner role 'reviewer' is no builtin — dev's builtin roles are build-host and agent"

    Where
    name         | what           | expected
    "build-host" | "a build host" | Dev::RunnerRole.build_host(labels: ["x"])
    "agent"      | "the agent"    | Dev::RunnerRole.agent(labels: ["x"])
  end

  test "a build host and the agent are both builtins; a declared, referenced or pooled role is not" do
    Expect
    Dev::RunnerRole.build_host(labels: ["x"]).builtin?
    !Dev::RunnerRole.build_host(labels: ["x"]).agent?
    !AGENT.builtin?
    !AGENT.agent?
    !Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS).as_referenced.builtin?
    !Dev::RunnerRole.pooled(pool: "agents", labels: ["ai-build"]).builtin?
  end

  test "the agent's slots are named and placed like a declared role's: <host>-agent, actions-runner-agent" do
    Expect
    Dev::RunnerRole.agent(labels: ["ai-build"]).slot_base("JPSFF") == "JPSFF-agent"
    Dev::RunnerRole.agent(labels: ["ai-build"]).dir_suffix == "agent"
  end

  test "two agents are equal when their labels and group are; an agent is never a build host of the same labels" do
    Expect
    Dev::RunnerRole.agent(labels: ["ai-build"]) == Dev::RunnerRole.agent(labels: ["ai-build"])
    Dev::RunnerRole.agent(labels: ["ai-build"]) != Dev::RunnerRole.agent(labels: ["ai-ask"])
    Dev::RunnerRole.agent(labels: ["ai-build"]) != Dev::RunnerRole.build_host(labels: ["ai-build"], confined: true)
  end

  # --- declared roles ----------------------------------------------------------

  test "a declared role with a pinned group and a job identity is org-scoped and named for its group's pool" do
    Expect
    AGENT.name == "agent"
    AGENT.labels == AGENT_LABELS
    AGENT.group == AGENT_GROUP
    AGENT.confined?
    AGENT.confinement == CONFINED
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
    !FARM.confined?
    FARM.pool_name == "Default"
  end

  test "a declared role may not declare no labels" do
    Expect
    assert_raises(Dev::RunnerRole::DeclarationError) { Dev::RunnerRole.declared(name: "farm", labels: []) }.is_a?(StandardError)
  end

  test "a declared role named after the #{builtin} builtin is declared, not the builtin: the kind tells them apart, never the name" do
    When
    role = Dev::RunnerRole.declared(name: name, labels: ["x"])

    Then
    role.declared?
    !role.builtin?
    role.name == name

    Where
    builtin      | name
    "build host" | "build-host"
    "agent"      | "agent"
  end

  test "a declared role sits in an unpinned group as readily as in a pinned one: the pins are the group owner's, and the role is org-scoped either way" do
    When
    role = Dev::RunnerRole.declared(name: "farm", labels: ["ue"], group: Dev::RunnerGroupContract.new(name: "ue-hosted"))

    Then
    role.org_scoped?
    role.pool_name == "ue-hosted"
    !role.group.owned?
  end

  # --- a declaration bound to its project ------------------------------------

  test "a declaration binds to the project's repo and version; its `group:` is an unpinned contract — what the group pins is the fleet's" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: CONFINED)

    When
    role = declaration.bind(repo: "d3mlabs/ai-flow", version: "2.4.1")

    Then "the bound role carries the address it was declared at — what every remedy names — and the version it was read at"
    role == AGENT_IN_UNPINNED_GROUP
    role.address == AGENT_ADDRESS
    role.version == "2.4.1"
    role.group == UNPINNED_AGENT_GROUP
    role.group.visibility == "selected"
    role.org_scoped?
  end

  test "a declaration's group visibility is carried into the bound group" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(name: "orchestrator", labels: ["ai-orchestrator"], group: "ai-orchestrator", visibility: "all")

    Expect
    declaration.bind(repo: "d3mlabs/ai-flow", version: "2.0.0").group == Dev::RunnerGroupContract.new(name: "ai-orchestrator", visibility: "all")
  end

  test "a declaration without a group binds to a role in no group, whatever the version — the version rides along as read" do
    Given
    declaration = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])

    Expect
    declaration.bind(repo: "d3mlabs/cellbound-3d", version: nil) == FARM
    declaration.bind(repo: "d3mlabs/cellbound-3d", version: "not-a-version").version == "not-a-version"
    declaration.bind(repo: "d3mlabs/cellbound-3d", version: "not-a-version").group.nil?
  end

  test "a declaration is a value of its name, labels, group, visibility and confinement" do
    Expect
    Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: CONFINED) == AGENT_DECLARATION
    Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, group: "ai-flow") != AGENT_DECLARATION
  end

  # --- a reference to another project's declaration (dev#701) ------------------

  AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: CONFINED)
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")

  class << self
    # A gh pin as the lock holds one: the release's tag as its version, the
    # repo it came from in its metadata. A class method: Where tables are
    # evaluated in class scope as the file loads.
    def gh_pin(name, version:, repo:)
      Dev::Deps::Dependency.new(name: name, integration: :gh, group: :app, version: version, hash: nil, metadata: { "repo" => repo })
    end
  end

  def gh_pin(name, version:, repo:)
    self.class.gh_pin(name, version: version, repo: repo)
  end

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

  test "a reference is an alias for the declaring repo's role: its address names no ref" do
    Expect
    AGENT_REFERENCE.address == Dev::RunnerRole::Address::AtRepo.new(repo: "d3mlabs/ai-flow", name: "agent")
    AGENT_REFERENCE.address.ref.nil?
    AGENT_REFERENCE.address.to_s == "d3mlabs/ai-flow:agent"
  end

  test "from a checkout whose lock pins the declaring project at #{version.inspect}, a reference reads at the series the pin is on: #{expected}" do
    Given "a lock pinning ai-flow (the repo spelled as GitHub may: case is not identity) beside an unrelated gh pin"
    pins = [
      gh_pin("UnrealEngine", version: "5.6.1-css-83", repo: "satisfactorymodding/UnrealEngine"),
      gh_pin("ai-flow", version: version, repo: "D3MLabs/AI-Flow"),
    ]

    Expect "the pin's major names the tag; its minor is drift within the series and does not enter"
    AGENT_REFERENCE.address_for(pins) == Dev::RunnerRole::Address.parse(expected)

    Where
    version          | expected
    "v1.4.2"         | "d3mlabs/ai-flow:agent@v1"
    "1.4.2"          | "d3mlabs/ai-flow:agent@v1"
    "v2.0.0"         | "d3mlabs/ai-flow:agent@v2"
    "v10.3.0-rc.1"   | "d3mlabs/ai-flow:agent@v10"
  end

  test "from a checkout whose lock pins nothing from the declaring project — #{what} — a reference reads at the project's own series: the bare address" do
    Expect
    AGENT_REFERENCE.address_for(pins) == AGENT_REFERENCE.address
    AGENT_REFERENCE.address_for(pins).ref.nil?

    Where
    what                                            | pins
    "an empty lock"                                 | []
    "gh pins from other repos only"                 | [gh_pin("UnrealEngine", version: "5.6.1-css-83", repo: "satisfactorymodding/UnrealEngine")]
    "a pin of the same name through another forge"  | [Dev::Deps::Dependency.new(name: "ai-flow", integration: :brew, group: :app, version: "1.4.2", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" })]
  end

  test "a lock pinning the declaring project at a version of no series (#{version.inspect}) is refused naming the pin and the two ways out" do
    When
    AGENT_REFERENCE.address_for([gh_pin("ai-flow", version: version, repo: "d3mlabs/ai-flow")])

    Then
    error = raises Dev::RunnerRole::Reference::PinNamesNoSeriesError
    error.message.include?("runner role 'agent' is referenced from d3mlabs/ai-flow, which this checkout's lock pins at #{version.inspect}")
    error.message.include?("a version of no series (v<major>)")
    error.message.include?("pin a release of the project (`gh \"d3mlabs/ai-flow\", \"^1\"` in dependencies.rb)")
    error.message.include?("address the role at a ref (--role d3mlabs/ai-flow:agent@<ref>)")

    Where
    version    | _
    "latest"   | nil
    "c0ffee1"  | nil
    "main"     | nil
  end

  # --- the address --------------------------------------------------------

  test "an address parses as owner/repo:name with an optional @ref — the repo form — and spells itself back — #{text}" do
    When
    address = Dev::RunnerRole::Address.parse(text)

    Then
    address.is_a?(Dev::RunnerRole::Address::AtRepo)
    [address.repo, address.org, address.name, address.ref] == ["d3mlabs/ai-flow", "d3mlabs", name, ref]
    address.to_s == text
    address == Dev::RunnerRole::Address::AtRepo.new(repo: "d3mlabs/ai-flow", name: name, ref: ref)

    Where
    text                                 | name           | ref
    "d3mlabs/ai-flow:agent"              | "agent"        | nil
    "d3mlabs/ai-flow:agent@main"         | "agent"        | "main"
    "d3mlabs/ai-flow:orchestrator@v2"    | "orchestrator" | "v2"
    "d3mlabs/ai-flow:agent@refs/tags/v1" | "agent"        | "refs/tags/v1"
  end

  test "an address parses as <project>:<name> with an optional @<version> — the pinned form, a role in a pinned roles archive — and spells itself back — #{text}" do
    When
    address = Dev::RunnerRole::Address.parse(text)

    Then
    address.is_a?(Dev::RunnerRole::Address::Pinned)
    [address.project, address.name, address.ref] == ["ai-flow", name, version]
    address.to_s == text
    address == Dev::RunnerRole::Address::Pinned.new(project: "ai-flow", name: name, ref: version)

    Where
    text                         | name           | version
    "ai-flow:agent"              | "agent"        | nil
    "ai-flow:agent@1.3.0"        | "agent"        | "1.3.0"
    "ai-flow:orchestrator@v1.3.0" | "orchestrator" | "v1.3.0"
  end

  test "the two forms are two identities: a repo's role and a pin's role of one name are not equal, and neither is a different ref" do
    Given
    at_repo = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
    pinned = Dev::RunnerRole::Address.parse("ai-flow:agent")

    Expect
    at_repo != pinned
    pinned != at_repo
    at_repo.hash != pinned.hash
    pinned != pinned.at("1.3.0")
    pinned.at("1.3.0") == Dev::RunnerRole::Address.parse("ai-flow:agent@1.3.0")
    pinned.at("1.3.0").without_ref == pinned
    pinned.without_ref.equal?(pinned)
    { at_repo => 1, pinned => 2 }.fetch(Dev::RunnerRole::Address.parse("ai-flow:agent")) == 2
  end

  test "a spelling that is neither owner/repo:name[@ref] nor <project>:<name>[@<version>] is refused naming both grammars — #{text.inspect}" do
    When
    Dev::RunnerRole::Address.parse(text)

    Then
    error = raises Dev::RunnerRole::Address::MalformedAddressError
    error.message.include?("is not a role address — owner/repo:name, optionally @ref")
    error.message.include?("or a role in a pinned roles archive, <project>:<name>, optionally @<version> (ai-flow:agent@1.3.0)")

    Where
    text                                 | _
    "agent"                              | nil
    "d3mlabs/ai-flow"                    | nil
    "d3mlabs/ai-flow:"                   | nil
    "d3mlabs/ai-flow:agent@"             | nil
    "ai-flow:agent@"                     | nil
    "ai-flow:"                           | nil
    ":agent"                             | nil
    "/ai-flow:agent"                     | nil
    "d3mlabs/:agent"                     | nil
    "d3mlabs/ai-flow/extra:agent"        | nil
    "d3mlabs/ai-flow:agent:orchestrator" | nil
    "ai-flow:agent:orchestrator"         | nil
    ""                                   | nil
  end

  test "an address is spelled where a --role value names a repo or a role in one; a bare name is not — #{text.inspect}" do
    Expect
    Dev::RunnerRole::Address.spelled?(text) == spelled

    Where
    text                      | spelled
    "agent"                   | false
    "ue-farm"                 | false
    "d3mlabs/ai-flow:agent"   | true
    "d3mlabs/ai-flow"         | true
    "ai-flow:agent"           | true
  end

  test "an address read at a ref, and stripped of it, keeps the role; the ref is part of identity" do
    Given
    address = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")

    Expect
    address.at("v1") == Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent@v1")
    address.at("v1").without_ref == address
    address.without_ref.equal?(address)
    address != address.at("v1")
    address.at("v1") != address.at("main")
  end

  test "an address in the repo form refuses a repo that is not an owner/repo, like a reference does" do
    When
    Dev::RunnerRole::Address::AtRepo.new(repo: "ai-flow", name: "agent")

    Then
    raises Dev::EnrolledRunner::MalformedRepoError
  end

  test "an addressed declaration binds to the address's repo at the project's version, or as the lane's shape" do
    Given "ai-flow's agent declaration read at v2 of a project at 2.4.1"
    address = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: address, repo: address.repo, ref: "v2", version: "2.4.1", declaration: AGENT_DECLARATION)

    Expect
    read.bind == AGENT_IN_UNPINNED_GROUP
    read.as_referenced == AGENT_DECLARATION.as_referenced
    read == Dev::RunnerRole::AddressedDeclaration.new(address: address, repo: address.repo, ref: "v2", version: "2.4.1", declaration: AGENT_DECLARATION)
    read != Dev::RunnerRole::AddressedDeclaration.new(address: address, repo: address.repo, ref: "main", version: "2.4.1", declaration: AGENT_DECLARATION)
  end

  test "a declaration read from a pinned archive binds to the pin's repo at the pinned version: the same role a dev.yml read gives, addressed by the pin" do
    Given "ai-flow's agent as its roles archive publishes it, pinned at 2.4.1 from d3mlabs/ai-flow"
    pinned = Dev::RunnerRole::Address.parse("ai-flow:agent@2.4.1")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: pinned, repo: "d3mlabs/ai-flow", ref: "2.4.1", version: "2.4.1", declaration: AGENT_DECLARATION)

    Expect "the bound role is the repo's: its address the repo form"
    read.bind == AGENT_IN_UNPINNED_GROUP
    read.bind.address == AGENT_ADDRESS
    read.bind.version == "2.4.1"
    read.address == pinned
    read != Dev::RunnerRole::AddressedDeclaration.new(address: pinned, repo: "d3mlabs/ai-flow-fork", ref: "2.4.1", version: "2.4.1", declaration: AGENT_DECLARATION)
  end

  # --- placement, for one release (plans#105) ------------------------------

  test "a declared role still carrying its group has the one-release notice, spelled as declared — #{what}" do
    Expect
    role.placement_notice.include?("runner role '#{role.name}' declares `#{spelled}`")
    role.placement_notice.include?("where its slots go, the group and its visibility, is the fleet owner's, declared in the fleet repo's pools file (plans#105)")
    role.placement_notice.include?("read from the role for one release")

    Where
    what                  | role         | spelled
    "a selected group"    | AGENT        | "group: ai-flow"
    "an open group"       | ORCHESTRATOR | "group: { name: ai-orchestrator, visibility: all }"
  end

  test "a role declaring no group, a build host in a human's group, a lane's shape and a pooled role carry no placement notice" do
    Expect
    FARM.placement_notice.nil?
    Dev::RunnerRole.build_host(labels: ["ue"], group: Dev::RunnerGroupContract.new(name: "ue-hosted")).placement_notice.nil?
    AGENT_DECLARATION.as_referenced.placement_notice.nil?
    Dev::RunnerRole.pooled(pool: "ai-flow", labels: AGENT_LABELS).placement_notice.nil?
    AGENT.at_repo_scope.placement_notice.nil?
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
    role.confinement == CONFINED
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

  # dev#1208: the fleet's management slot's role — `fleet`, the labels the
  # fleet gave it, no group, no confinement, declared nowhere and not one
  # of dev's builtins either — is what a slot whose record says so plays,
  # whatever its labels or the roles at hand.
  test "a management role is named fleet over its labels, unconfined, in no group, neither builtin nor declared; a slot recording one plays it before any other reading" do
    Given
    role = Dev::RunnerRole.management(labels: ["fleet", "host-jpd-mbp"])

    Expect
    role.name == "fleet"
    role.labels == ["fleet", "host-jpd-mbp"]
    role.group.nil?
    role.confinement == Dev::RunnerRole::Confinement::NONE
    role.management?
    !role.builtin?
    !role.declared?
    role.address.nil?
    role.slot_base("jpd-mbp") == "jpd-mbp-fleet"
    role == Dev::RunnerRole.management(labels: ["fleet", "host-jpd-mbp"])
    Dev::RunnerRole.for_slot(pool: "Default", labels: ["fleet", "host-jpd-mbp"], declared: { "agent" => AGENT_DECLARATION }, management: true) == role
    Dev::RunnerRole.for_slot(pool: "Default", labels: nil, management: true) == Dev::RunnerRole.management(labels: [])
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
  test "for a slot whose record names a confined identity, a role no declaration names is confined — #{description}" do
    Expect
    Dev::RunnerRole.for_slot(pool: pool, labels: labels, declared: declared, confined: true) == expected
    expected.confined?

    Where
    description                                   | pool      | labels       | declared             | expected
    "a pooled role"                               | "ai-flow" | AGENT_LABELS | {}                   | Dev::RunnerRole.pooled(pool: "ai-flow", labels: AGENT_LABELS, confined: true)
    "a build host (a declared role at its repo)"  | "Default" | AGENT_LABELS | {}                   | Dev::RunnerRole.build_host(labels: AGENT_LABELS, confined: true)
  end

  test "a declaration at hand outranks the record's confinement: the declared role is the slot's, confinement and all" do
    Expect
    Dev::RunnerRole.for_slot(pool: "ai-orchestrator", labels: ["ai-orchestrator"], declared: { "orchestrator" => ORCHESTRATOR }, confined: true) == ORCHESTRATOR
    !ORCHESTRATOR.confined?
  end

  # dev#1217: the record names the builtin; no declaration, pool or label
  # set outranks it — the agent is the slot's before any matching.
  test "for a slot whose record is dev's agent: the agent, with GitHub's labels and the pool's group, whatever is declared — #{description}" do
    Expect
    Dev::RunnerRole.for_slot(pool: pool, labels: labels, declared: declared, confined: true, agent: true) == expected

    Where
    description                                        | pool      | labels       | declared             | expected
    "in an org group, labels a declared role claims"   | "ai-flow" | AGENT_LABELS | { "agent" => AGENT } | Dev::RunnerRole.agent(labels: AGENT_LABELS, group: Dev::RunnerGroupContract.new(name: "ai-flow"))
    "at a repo"                                        | "Default" | ["ai-build"] | {}                   | Dev::RunnerRole.agent(labels: ["ai-build"])
    "a lost slot has no labels left"                   | "agents"  | nil          | {}                   | Dev::RunnerRole.agent(labels: [], group: Dev::RunnerGroupContract.new(name: "agents"))
  end

  test "a pooled role is named for its pool, sits in an unpinned group, and judges nothing" do
    Given
    role = Dev::RunnerRole.pooled(pool: "ai-orchestrator", labels: ["ai-orchestrator"])

    Expect
    role.pooled?
    role.name == "ai-orchestrator"
    role.pool_name == "ai-orchestrator"
    !role.org_scoped?
    !role.confined?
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

  test "a role in an unpinned group (a dev.yml `group:`) expects the target repo through whatever the group's owner pinned: nothing of its own to hold GitHub against" do
    When
    reach = AGENT_IN_UNPINNED_GROUP.expected_reach(Dev::Reach::Target.new(repo: "d3mlabs/snappy", public: false, org_scoped: true))

    Then
    reach.repos == Set["d3mlabs/snappy"]
    reach.workflows == Dev::Reach::GROUPS
    reach.defers_workflows?
    !reach.pinned?
    reach.labels == Set.new(AGENT_LABELS)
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

  test "two roles are equal when their name, labels, group, confinement, kind, address and version are" do
    Expect
    AGENT == Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, confinement: CONFINED, address: AGENT_ADDRESS, version: "2.4.1")
    AGENT != Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, address: AGENT_ADDRESS, version: "2.4.1")
    AGENT != Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, confinement: CONFINED, version: "2.4.1")
    AGENT != Dev::RunnerRole.declared(name: "agent", labels: AGENT_LABELS, group: AGENT_GROUP, confinement: CONFINED, address: AGENT_ADDRESS, version: "2.4.2")
    AGENT.at_repo_scope.version == "2.4.1"
    Dev::RunnerRole.build_host(labels: ["x"]) != Dev::RunnerRole.pooled(pool: "Default", labels: ["x"])
  end

  # --- confinement (plans#95) -------------------------------------------------

  test "confinement is the declaration's need; the user is one name on every host — #{description}" do
    Expect
    confinement.confined? == confined
    confinement.user == user

    Where
    description                                 | confinement                             | confined | user
    "unconfined: no user"                       | Dev::RunnerRole::Confinement::NONE      | false    | nil
    "confined: ai-agent"                        | Dev::RunnerRole::Confinement::CONFINED  | true     | "ai-agent"
  end

  test "the one confined identity is a constant the rest of dev reads, never a second spelling" do
    Expect
    Dev::RunnerRole::Confinement::USER == "ai-agent"
  end

  test "two confinements are equal when their need is" do
    Expect
    Dev::RunnerRole::Confinement::CONFINED == Dev::RunnerRole::Confinement.new(confined: true)
    Dev::RunnerRole::Confinement::NONE == Dev::RunnerRole::Confinement.new(confined: false)
    Dev::RunnerRole::Confinement::NONE != Dev::RunnerRole::Confinement::CONFINED
  end
end

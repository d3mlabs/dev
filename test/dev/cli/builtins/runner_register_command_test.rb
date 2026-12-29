# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/runner_register_command"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile_store"
require "dev/engine_provisioner"
require "dev/engine_resources"
require "dev/enrolled_runner"
require "dev/environment_image"
require "dev/host_reach"
require "dev/job_gh_token"
require "dev/job_identity"
require "dev/lifecycle/project_version"
require "dev/runner_discovery"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/runner_setup_config"
require "dev/runner_teardown"
require "dev/retired_job_hook"
require "dev/runner_user"
require "dev/wsl_runner_host"
require "etc"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "support/recording_ui"
require "tmpdir"

# The GitHub-side registry seam: answers find from a canned map and
# records amends; knows an org's runner groups ([org, name] => Group;
# every org has the standing groups — an unpinned Default open to all
# repos, and the fleet's pinned ai-flow groups unless `fleet: false` —
# unless a test says otherwise), which group each runner id sits in, each group's selected
# repos, and the repos themselves (private, with a derived id, unless
# named) — and records every group write.
class FakeRegistry
  attr_reader :amends, :group_writes

  # The pins the harness checkout's ai-flow roles carry: its workflows at
  # its series (the ai-flow checkout is at 2.0.0, its repo d3mlabs/cellbound-3d).
  PINS = %w[
    d3mlabs/cellbound-3d/.github/workflows/ai-commands.yml@refs/tags/v2
    d3mlabs/cellbound-3d/.github/workflows/origin-firing.yml@refs/tags/v2
  ].freeze

  class << self
    def group(id:, name:, visibility: "selected", pinned: false, allows_public: false, pins: PINS)
      Dev::RunnerRegistry::Group.new(id: id, name: name, visibility: visibility, allows_public_repositories: allows_public,
        restricted_to_workflows: pinned, selected_workflows: pinned ? pins : [])
    end

    # The groups every org has unless a test says otherwise: an unpinned
    # Default open to all repos, and — at a `fleet:` org — ai-flow's two
    # groups as the fleet made them, pinned (dev#1218: a role's `group:`
    # names a group it pins nothing of — the pins are the fleet's pools
    # file's — so register joins a group that is there and makes none).
    def standing_groups(fleet:)
      standing = { "Default" => group(id: 1, name: "Default", visibility: "all") }
      return standing unless fleet

      standing.merge(
        "ai-flow" => group(id: 7, name: "ai-flow", pinned: true),
        "ai-orchestrator" => group(id: 8, name: "ai-orchestrator", visibility: "all", pinned: true, allows_public: true),
      )
    end
  end

  # The ids the fleet's standing groups carry, for a test's selection or placement.
  AI_FLOW_GROUP_ID = 7
  AI_ORCHESTRATOR_GROUP_ID = 8

  def initialize(runners: {}, groups: {}, placements: {}, selections: {}, repositories: {}, refused: [], fleet: true)
    @runners = runners
    @groups = groups
    @standing = self.class.standing_groups(fleet: fleet)
    @placements = placements
    @selections = selections
    @repositories = repositories
    @refused = refused
    @amends = []
    @group_writes = []
  end

  # Scopes GitHub refuses this login at (403), lifted by a refresh.
  def grant_all!
    @refused.clear
  end

  def find(scope:, name:)
    refuse!(scope)
    @runners[[scope, name]]
  end

  def amend!(scope:, runner_id:, labels:)
    @amends << [scope, runner_id, labels]
  end

  def group(org:, name:)
    refuse!(org)
    @groups[[org, name]] || @standing[name]
  end

  def refuse!(scope)
    return unless @refused.include?(scope)

    raise Dev::RunnerRegistry::QueryError, "could not list at #{scope}: gh: You must be an org admin (HTTP 403)"
  end

  def create_group!(org:, name:, visibility:, allows_public_repositories:, selected_workflows:)
    @group_writes << [:create, org, name, visibility, allows_public_repositories, selected_workflows]
    @groups[[org, name]] = Dev::RunnerRegistry::Group.new(id: 99, name: name, visibility: visibility, allows_public_repositories: allows_public_repositories,
      restricted_to_workflows: !selected_workflows.empty?, selected_workflows: selected_workflows)
  end

  def update_group!(org:, group_id:, selected_workflows:, visibility: nil, allows_public_repositories: nil)
    @group_writes << [:update, org, group_id, visibility, allows_public_repositories, selected_workflows]
    before = @groups.values.find { |group| group.id == group_id }
    Dev::RunnerRegistry::Group.new(
      id: group_id, name: before.name, visibility: visibility || before.visibility,
      allows_public_repositories: allows_public_repositories.nil? ? before.allows_public_repositories : allows_public_repositories,
      restricted_to_workflows: !selected_workflows.empty?, selected_workflows: selected_workflows,
    )
  end

  def group_of(org:, runner_id:)
    @placements[[org, runner_id]]
  end

  def group_repositories(org:, group_id:)
    @selections.fetch([org, group_id], [])
  end

  def select_group_repositories!(org:, group_id:, repository_ids:)
    @group_writes << [:select, org, group_id, repository_ids]
  end

  def place_in_group!(org:, group_id:, runner_id:)
    @group_writes << [:place, org, group_id, runner_id]
  end

  def repository(repo)
    @repositories[repo] || Dev::RunnerRegistry::Repository.new(id: repo.sum, full_name: repo, visibility: "private")
  end
end unless defined?(FakeRegistry)

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerRegisterCommandTest < Minitest::Test
  include SorbetHelper

  # ai-flow's roles as a checkout declares them (its dev.yml `runner_roles:`),
  # registered here with `--role agent` / `--role orchestrator` from the
  # harness's checkout (Harness#agent_context: the ai-flow checkout at
  # AI_FLOW_VERSION, resolving to d3mlabs/cellbound-3d), so AGENT and
  # ORCHESTRATOR are those declarations bound there — pins at @v2
  # (FakeRegistry::PINS).
  AI_FLOW_WORKFLOWS = %w[.github/workflows/ai-commands.yml .github/workflows/origin-firing.yml].freeze
  AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: %w[ai-ask ai-edit ai-split ai-build ai-learn], group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  ORCHESTRATOR_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "orchestrator", labels: ["ai-orchestrator"], group: "ai-orchestrator", visibility: Dev::RunnerGroupContract::ALL,
  )
  AI_FLOW_ROLES = { "agent" => AGENT_DECLARATION, "orchestrator" => ORCHESTRATOR_DECLARATION }.freeze
  AI_FLOW_VERSION = "2.0.0"
  AGENT = AGENT_DECLARATION.bind(repo: "d3mlabs/cellbound-3d", version: AI_FLOW_VERSION)
  class << self
    # The agent role bound to another checkout's repo at the same series: the
    # pins are spelled with the declaring repo (RunnerRole::Declaration#bind).
    def agent_at(repo)
      AGENT_DECLARATION.bind(repo: repo, version: "2.0.0")
    end

    def pins_at(repo)
      AI_FLOW_WORKFLOWS.map { |path| "#{repo}/#{path}@refs/tags/v2" }
    end
  end
  ORCHESTRATOR = ORCHESTRATOR_DECLARATION.bind(repo: "d3mlabs/cellbound-3d", version: "2.0.0")
  AGENT_LABELS = AGENT.labels
  # Yesterday's agent vocabulary, one label short: drift within the family
  # (the set still shares labels with the role), amended in place.
  STALE_AGENT_LABELS = AGENT_LABELS.take(AGENT_LABELS.length - 1)
  # A dev.yml role of a checkout's own, confined but in no group:
  # repo-scoped, its work step runs as ai-agent (the one confined
  # identity, RunnerRole::Confinement::USER).
  FARM = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], confinement: Dev::RunnerRole::Confinement::CONFINED)
  # A checkout's reference to ai-flow's agent role (dev#701) — an alias
  # for the address `d3mlabs/ai-flow:agent` — the lock pin of ai-flow at
  # 2.4.1 (what the reach check reads, and whose major names the series
  # the reference reads at: `@v2`, AGENT_AT_V2), ai-flow's declaration as
  # read at its series tag v2 by address (ADDRESSED_AGENT) and through the
  # reference (ADDRESSED_AGENT_AT_V2), and the role as a lane borrows it,
  # at repo scope.
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  AGENT_AT_V2 = AGENT_ADDRESS.at("v2")
  AI_FLOW_PIN = Dev::Deps::Dependency.new(
    name: "ai-flow", integration: :gh, group: :app, version: "2.4.1", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" },
  )
  AI_FLOW_AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  ADDRESSED_AGENT = Dev::RunnerRole::AddressedDeclaration.new(address: AGENT_ADDRESS, repo: AGENT_ADDRESS.repo, ref: "v2", version: "2.4.1", declaration: AI_FLOW_AGENT_DECLARATION)
  ADDRESSED_AGENT_AT_V2 = Dev::RunnerRole::AddressedDeclaration.new(address: AGENT_AT_V2, repo: AGENT_AT_V2.repo, ref: "v2", version: "2.4.1", declaration: AI_FLOW_AGENT_DECLARATION)
  REFERENCED_AGENT = AI_FLOW_AGENT_DECLARATION.as_referenced

  # Class methods, defined ahead of the tests: Where tables are evaluated
  # in class scope as the file loads.
  class << self
    # The runner user a host handed to `ci` resolves (RunnerUser.for_host),
    # as register's usage reads it: a name, no host probed.
    def ci_identity
      Dev::RunnerUser.new(name: "ci", home_of: ->(_user) { nil }, brew: nil, path: "/usr/bin", tap: nil, operator: "human", ui: RecordingUi.new)
    end
  end

  # --- usage ------------------------------------------------------------

  test "every flag register declares carries a description, so `dev runner register --help` explains each" do
    Given "the command as the CLI builds it, its host seams answered off"
    command = usage_command

    Expect "no flag lists by name alone"
    command.flags.all? { |flag| !flag.desc.empty? }
    command.flags.map(&:name) == [
      "--org", "--role", "--labels", "--slots", "--group",
      "--dir", "--name", "--repo", "--yes"
    ]
  end

  # --- label + scope resolution ---------------------------------------

  test "bare register derives the repo label from the repo name — lowercased, dashes kept, never from dev.yml name:" do
    Given "a checkout gh resolves to #{repo}, whose dev.yml name: differs"
    harness = build_harness(repo: repo)
    context = harness.build_context(name: "Cellbound3D")

    When "running register with no flags"
    harness.command.call(args: no_args, context: context)

    Then "the label is the repo's name as GitHub spells it, repo-scoped, dir/name defaulted; the setup is told the repo and speaks on the context's Ui"
    config, setup_repo, org, _as_user, ui = harness.wirings.fetch(0)
    config == Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: [label]))
    setup_repo == repo
    org == false
    ui.equal?(harness.ui)

    Cleanup
    harness.remove!

    Where
    repo                      | label
    "d3mlabs/cellbound-3d"    | "cellbound-3d"
    "d3mlabs/unreal-engine"   | "unreal-engine"
    "JPDuchesne/snappy"       | "snappy"
    "D3MLabs/Cellbound-3D"    | "cellbound-3d"
  end

  test "--repo overrides the scope and therefore the derived label; gh is not asked" do
    Given "a checkout of one repo, registering for another"
    asked = []
    harness = build_harness(repo: "d3mlabs/cellbound-3d", repo_resolver: ->(override) {
      asked << override
      override || "d3mlabs/cellbound-3d"
    })

    When "running register with --repo and no --labels"
    harness.command.call(args: parsed_args(harness.command, ["--repo", "d3mlabs/unreal-engine"]), context: harness.build_context(name: "Cellbound3D"))

    Then "the label follows the override, which is also what the setup is wired with"
    config, setup_repo, _org = harness.wirings.fetch(0)
    config.labels == "unreal-engine"
    setup_repo == "d3mlabs/unreal-engine"
    asked == ["d3mlabs/unreal-engine"]

    Cleanup
    harness.remove!
  end

  test "bare register derives the same enrolled runner the lookup asks GitHub for — one derivation, not two" do
    Given "a checkout"
    harness = build_harness(repo: "d3mlabs/cellbound-3d")

    When "running register with no flags"
    harness.command.call(args: no_args, context: harness.build_context(name: "Cellbound3D"))

    Then "the label is EnrolledRunner's, so what register enrolls is what the remote dispatch will find"
    harness.wirings.fetch(0).fetch(0).labels == Dev::EnrolledRunner.for("d3mlabs/cellbound-3d").label

    Cleanup
    harness.remove!
  end

  test "--repo without an owner is refused before anything converges: a bare name would enroll at an org scope" do
    Given "a harness"
    harness = build_harness

    When "registering for a repo spelled without its owner"
    harness.command.call(args: parsed_args(harness.command, ["--repo", "cellbound-3d"]), context: harness.build_context(name: "Cellbound3D"))

    Then
    error = raises Dev::EnrolledRunner::MalformedRepoError
    error.message.include?("cellbound-3d")
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
  end

  test "the operator's gh login is probed before anything converges: an org it cannot read runner groups at is a refusal with the fix, not a backtrace after sudo and brew ran (dev#493)" do
    Given "an org this login cannot administer, and no terminal to answer with"
    registry = FakeRegistry.new(refused: ["d3mlabs"])
    harness = build_harness(registry: registry, scope: "d3mlabs", runner_user: fake_runner_user(name: "runner", home: "/home/runner"))

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-orchestrator"]), context: harness.projectless_context)

    Then "refused, naming the fix; no contract converged, no runner user touched, nothing enrolled"
    _ * harness.ui.confirm >> false
    error = raises Dev::OperatorAccess::RefusedError
    error.message.include?("gh auth refresh -h github.com -s admin:org")
    harness.events == []
    harness.wirings == []
    harness.factory_uis == []

    Cleanup
    harness.remove!
  end

  test "at a terminal the refusal offers the refresh; granted, the registration goes on as if nothing happened" do
    Given
    registry = FakeRegistry.new(refused: ["d3mlabs"], groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) })
    refreshed = []
    harness = build_harness(registry: registry, scope: "d3mlabs", refresher: ->(scope) {
      refreshed << scope
      registry.grant_all!
      true
    })

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-orchestrator"]), context: harness.projectless_context)

    Then
    _ * harness.ui.confirm >> true
    refreshed == ["admin:org"]
    harness.wirings.last.first.labels == "ai-orchestrator"

    Cleanup
    harness.remove!
  end

  # dev#965: dev knows no ai-flow vocabulary of its own. The agent and
  # orchestrator roles are a checkout's declarations like any other,
  # registered with `--role` from that checkout (the one-release aliases
  # `--ai-flow` and `--labels ai-orchestrator` of dev#657 are gone).
  # plans#95: the scope is the declaration's — a grouped role is the
  # org's pool without `--org`.
  test "--role agent from the declaring checkout: the full label set, the ai-flow group, the ai-agent identity, bound to the checkout's repo and series, at the org — no --org needed" do
    Given "a harness"
    harness = build_harness

    When "registering the org agent host"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "the declared role, enrolled at the org; its job identity converged; nothing warned"
    config, _repo, org = harness.wirings.fetch(0)
    config.role == AGENT
    config.labels == AGENT_LABELS.join(",")
    !config.labels.include?("ai-orchestrator")
    org == true
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("alias") || text.include?("implied") }

    Cleanup
    harness.remove!
  end

  # plans#95, after the one-release notice (dev#1042): the scope is the
  # declaration's, so `--org` beside a grouped role says nothing and is
  # refused before anything converges — nothing legitimate spells it.
  test "--org beside a grouped role is refused naming the declaration as the scope and --labels as the flag's one use: #{what}" do
    Given
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    harness = build_harness(scope: "d3mlabs", repo_resolver: ->(override) { override || "d3mlabs/ai-flow" }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--role", role]), context: context.call(harness))

    Then "refused, nothing converged or enrolled, no notice"
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::ScopeContradictionError
    error.message.include?("runner role 'agent' registers at its project's org, in group 'ai-flow', without --org")
    error.message.include?("the scope is the declaration's (group: in dev.yml)")
    error.message.include?("--org goes with --labels alone, a human's pool")
    error.message.end_with?("drop --org")
    harness.events == []
    harness.wirings == []
    harness.registrations == []
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("implied") }

    Cleanup
    harness.remove!

    Where
    what                                     | role                     | context
    "a name from the declaring checkout"     | "agent"                  | ->(harness) { harness.agent_context }
    "an address from no checkout"            | "d3mlabs/ai-flow:agent"  | ->(harness) { harness.projectless_context }
  end

  test "--role orchestrator --slots 2: a thin pool in its own open group — the fleet's, joined as it is, nothing admitted — with no job identity (plans#53, dev#495)" do
    Given "an org with the fleet's groups"
    registry = FakeRegistry.new
    harness = build_harness(registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "orchestrator", "--slots", "2"]), context: harness.agent_context)

    Then "two slots named <host>-orchestrator[-n] carrying the label, in the ai-orchestrator group, which is open to every repo; nothing written to any group; the only identity converged is the checkout's agent declaration's (the host step), none the orchestrator's — no slot is told of one"
    harness.wirings.drop(1).map { |config, _repo, _org| config.labels } == ["ai-orchestrator", "ai-orchestrator"]
    harness.wirings.drop(1).map { |config, _repo, _org| config.group } == ["ai-orchestrator", "ai-orchestrator"]
    harness.wirings.drop(1).map { |config, _repo, _org| config.name } == ["mac1-orchestrator", "mac1-orchestrator-2"]
    registry.group_writes == []
    harness.out.string.include?("may use group 'ai-orchestrator' (open to every repo at d3mlabs)")
    harness.identities.map(&:first) == ["ai-agent"]
    harness.events == [[:converge], [:run], [:run]]

    Cleanup
    harness.remove!
  end

  test "--labels naming ai-flow's labels is a custom set like any other: dev knows no ai-flow vocabulary" do
    Given
    harness = build_harness(scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-build,ai-orchestrator"]), context: harness.projectless_context)

    Then "a build host in Default carrying the set as typed; no identity, no warning"
    config = harness.wirings.fetch(0).fetch(0)
    config.role == Dev::RunnerRole.build_host(labels: %w[ai-build ai-orchestrator])
    config.group.nil?
    harness.identities == []
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("alias") }

    Cleanup
    harness.remove!
  end

  # dev#1217: dev's second builtin. Its labels are the pool's, typed as a
  # build host's are; unlike a build host it is confined, and its record
  # names the builtin with no address to keep.
  test "--role agent --labels … enrolls dev's confined agent with the labels typed, named <host>-agent; no dev.yml read — #{where}" do
    Given
    registry = FakeRegistry.new(groups: { ["d3mlabs", "agents"] => FakeRegistry.group(id: 5, name: "agents") })
    harness = build_harness(registry: registry, scope: scope, repo: "d3mlabs/dev", hostname: "mac1")

    When
    harness.command.call(args: parsed_args(harness.command, words), context: harness.projectless_context)

    Then "the builtin, confined, in the group named or none; ai-agent converged and recorded; the record the builtin's name and no address"
    config, _repo, org = harness.wirings.fetch(0)
    config.role == Dev::RunnerRole.agent(labels: %w[ai-build ai-ask], group: group && Dev::RunnerGroupContract.new(name: group))
    config.role.agent?
    config.role.confined?
    config.labels == "ai-build,ai-ask"
    config.group == group
    harness.wirings.last.first.name == "mac1-agent"
    org == at_org
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    registration = harness.registrations.fetch(0).fetch(1)
    registration.agent?
    registration.role == "agent"
    registration.role_address.nil?
    registration.confined_as == "ai-agent"
    registration.org == at_org
    registration.command == command
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("alias") || text.include?("implied") }

    Cleanup
    harness.remove!

    Where
    where                | words                                                                            | scope         | group    | at_org | command
    "a pool at the org"  | ["--org", "--role", "agent", "--labels", "ai-build,ai-ask", "--group", "agents"] | "d3mlabs"     | "agents" | true   | "dev runner register --org --role agent --labels <labels>"
    "a repo's own"       | ["--role", "agent", "--labels", "ai-build,ai-ask", "--repo", "d3mlabs/dev"]      | "d3mlabs/dev" | nil      | false  | "dev runner register --role agent --labels <labels> --repo d3mlabs/dev"
  end

  test "--role build-host --labels … is the build host `--labels` alone enrolls: the builtin spelled by name" do
    Given
    harness = build_harness(scope: "d3mlabs/dev", repo: "d3mlabs/dev")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "build-host", "--labels", "dev", "--repo", "d3mlabs/dev"]), context: harness.projectless_context)

    Then
    config = harness.wirings.fetch(0).fetch(0)
    config.role == Dev::RunnerRole.build_host(labels: ["dev"])
    harness.identities == []
    harness.registrations.fetch(0).fetch(1).build_host?

    Cleanup
    harness.remove!
  end

  test "--role agent without --labels from a checkout declaring a role of that name still resolves the checkout's: the builtin is named by its --labels" do
    Given "ai-flow's checkout, its own `agent` declared (before ai-flow#271)"
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    config = harness.wirings.fetch(0).fetch(0)
    config.role == AGENT
    config.role.declared?
    !config.role.agent?

    Cleanup
    harness.remove!
  end

  test "--labels overrides any derivation" do
    Given "a checkout whose derived label would differ"
    harness = build_harness
    context = harness.build_context(name: "UnrealEngine")

    When "registering with an explicit custom set"
    harness.command.call(args: parsed_args(harness.command, ["--labels", "macos,ue-editor"]), context: context)

    Then
    harness.wirings.fetch(0).fetch(0).labels == "macos,ue-editor"

    Cleanup
    harness.remove!
  end

  test "--org without a role or labels raises: a human's pool has no labels to derive, and a role needs no flag" do
    Given "a harness"
    harness = build_harness

    When "registering org-scoped with no label source"
    harness.command.call(args: parsed_args(harness.command, ["--org"]), context: harness.build_context(name: "Cellbound3D"))

    Then
    raises ArgumentError

    Cleanup
    harness.remove!
  end

  test "bare register outside a project raises: nothing to derive from" do
    Given "a harness"
    harness = build_harness

    When "registering with no checkout and no labels"
    harness.command.call(args: no_args, context: harness.projectless_context)

    Then
    raises ArgumentError

    Cleanup
    harness.remove!
  end

  test "register applies --dir/--name/--repo flags: a build host for another repo, at that repo" do
    Given "a harness"
    harness = build_harness(scope: "d3mlabs/unreal-engine")

    When "running with identity overrides"
    words = ["--labels", "ue-engine", "--dir", "~/actions-runner-ue",
             "--name", "gaming-box", "--repo", "d3mlabs/unreal-engine"]
    harness.command.call(args: parsed_args(harness.command, words), context: harness.projectless_context)

    Then
    config, repo, org = harness.wirings.fetch(0)
    config == Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["ue-engine"]), dir: "~/actions-runner-ue", name: "gaming-box")
    repo == "d3mlabs/unreal-engine"
    org == false

    Cleanup
    harness.remove!
  end

  # --- the idempotent converge ----------------------------------------

  test "a fresh scope runs the full enrollment for a role with a job identity: converge -> enroll -> after_enroll" do
    Given "no local enrollment serves the scope; the checkout declares ue-farm confined"
    harness = build_harness
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => FARM })

    When "registering"
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then "the ceremony runs end to end with the enrolled dir, the identity ai-agent"
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.events == [
      [:converge],
      [:run],
      [:after_enroll, "/tmp/runner-dir", 1],
    ]

    Cleanup
    harness.remove!
  end

  test "a build host has no job identity: its jobs run as the enrolling user, so nothing converges but the enrollment" do
    Given "no local enrollment serves the scope"
    harness = build_harness

    When "registering the checkout's build host"
    harness.command.call(args: no_args, context: harness.build_context(name: "Cellbound3D"))

    Then
    harness.identities == []
    harness.events == [[:run]]

    Cleanup
    harness.remove!
  end

  test "an enrolled scope with drifted labels is amended in place, never re-enrolled" do
    Given "this host already serves the org, with yesterday's label set (one label short), in a repo-named dir"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "mac-box", agent_id: 42)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac-box"] => Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: STALE_AGENT_LABELS, status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When "registering the agent host"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "one label amend; the service and dir stay put; the identity still converges"
    registry.amends == [["d3mlabs", 42, AGENT_LABELS]]
    harness.events == [
      [:converge],
      [:after_enroll, dir, 1],
    ]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "an enrolled scope with current labels is a no-op amend" do
    Given "the enrollment already advertises the desired set"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "box", agent_id: 7)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs/cellbound-3d", "box"] => Dev::RunnerRegistry::Runner.new(id: 7, custom_labels: ["cellbound-3d"], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs/cellbound-3d")

    When "re-running register"
    harness.command.call(args: no_args, context: harness.build_context(name: "Cellbound3D"))

    Then "nothing is amended and nothing re-enrolls; the slot's state is one note with its glyph"
    registry.amends == []
    harness.events == []
    harness.ui.rows == [[:note, "{{v}} Runner 'box' already serves d3mlabs/cellbound-3d with labels cellbound-3d — nothing to amend", 0]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a local enrollment GitHub has lost re-enrolls into the same dir — its record names no pool, so whichever role registers takes it over" do
    Given "a .runner record in Default whose runner is gone server-side"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "mac-box")
    harness = build_harness(home: home, registry: FakeRegistry.new, scope: "d3mlabs")

    When "registering"
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-build"]), context: harness.projectless_context)

    Then "the re-enrollment reuses the discovered dir, not a label-derived one"
    harness.events == [[:run]]
    harness.wirings.fetch(1).fetch(0).dir == dir

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  # --- superseded enrollments (#238) -------------------------------------

  test "two local enrollments for the scope: register lists them, asks, and on yes unregisters both then enrolls fresh" do
    Given "the --replace aftermath: a legacy dir owning the service, a newer dir owning the (online) registration"
    home = Dir.mktmpdir("operator-home-")
    legacy = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    File.write(File.join(legacy, ".service"), "unit\n")
    newer = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    registry = FakeRegistry.new(
      runners: { ["JPDuchesne/snappy", "JPSFF"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy")

    When "registering in the snappy checkout"
    harness.command.call(args: no_args, context: harness.build_context(name: "snappy"))

    Then "both are torn down, then the fresh ceremony runs into the default (label-derived) dir"
    1 * harness.ui.confirm("Unregister these and enroll fresh?") >> true
    harness.torn_down.map(&:dir) == [legacy, newer]
    harness.events == [[:run]]
    harness.wirings.last.fetch(0) == Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["snappy"]))
    registry.amends == []
    harness.ui.rows.reject { |row| row.fetch(0) == :frame }.first(3) == [
      [:note, "{{x}} JPDuchesne/snappy has 2 local enrollments named 'JPSFF' — the enrollment on disk is not what should be serving GitHub:", 0],
      [:note, "    ~/actions-runner (service installed)", 0],
      [:note, "    ~/actions-runner-snappy (no service)", 0],
    ]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "one local enrollment whose runner GitHub lists offline: register asks; --yes answers for it" do
    Given "a registration nothing is running"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    registry = FakeRegistry.new(
      runners: { ["JPDuchesne/snappy", "JPSFF"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "offline") },
    )
    harness = build_harness(home: home, registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy")

    When "registering with --yes"
    harness.command.call(args: parsed_args(harness.command, ["--yes"]), context: harness.build_context(name: "snappy"))

    Then "no prompt; torn down and enrolled fresh; nothing amended"
    0 * harness.ui.confirm
    harness.torn_down.map(&:dir) == [dir]
    harness.events == [[:run]]
    registry.amends == []
    harness.out.string.include?("offline")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "declining leaves everything as it was and prints one unregister command per enrollment, exiting non-zero" do
    Given "two enrollments and an operator who says no"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    harness = build_harness(home: home, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy")

    When "registering"
    harness.command.call(args: no_args, context: harness.build_context(name: "snappy"))

    Then "the refusal is the error the CLI maps to exit 1, carrying the remedy; nothing ran"
    1 * harness.ui.confirm >> false
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::SupersededEnrollmentsError
    error.message.include?("dev runner unregister ~/actions-runner\n")
    error.message.include?("dev runner unregister ~/actions-runner-snappy")
    harness.torn_down == []
    harness.events == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "one local enrollment, online: the amend path, no question asked" do
    Given "the steady state"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    registry = FakeRegistry.new(
      runners: { ["JPDuchesne/snappy", "JPSFF"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy")

    When "registering"
    harness.command.call(args: no_args, context: harness.build_context(name: "snappy"))

    Then
    0 * harness.ui.confirm
    harness.torn_down == []
    harness.events == []
    harness.out.string.include?("nothing to amend")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "--dir skips the detection along with discovery" do
    Given "two enrollments discovery would flag"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    harness = build_harness(home: home, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy")

    When "registering with an explicit dir"
    harness.command.call(args: parsed_args(harness.command, ["--dir", "~/actions-runner-other"]), context: harness.build_context(name: "snappy"))

    Then
    0 * harness.ui.confirm
    harness.torn_down == []
    harness.events == [[:run]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "--dir skips discovery: the dir is the operator's to pick" do
    Given "an enrollment discovery would have found"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "mac-box", agent_id: 42)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac-box"] => Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: ["x"], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When "registering with an explicit dir"
    words = ["--org", "--labels", "ai-build", "--dir", "~/actions-runner-heavy"]
    harness.command.call(args: parsed_args(harness.command, words), context: harness.projectless_context)

    Then "the full enrollment runs there; no amend"
    harness.events == [[:run]]
    registry.amends == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  # --- slots: a host's concurrency at a scope (dev#470) ------------------

  test "--slots 3 on a fresh scope enrolls three slots named from the role: <host>-agent, then -2 and -3 beside it" do
    Given "no enrollment at the org, a host named mac1"
    harness = build_harness(scope: "d3mlabs", hostname: "mac1")

    When "registering the agent host with three slots"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "3"]), context: harness.agent_context)

    Then "one converge, then three enrollments, each followed by its after_enroll; every slot is named from <host>-agent and placed from slot 1's dir"
    harness.events == [
      [:converge],
      [:run], [:after_enroll, "/tmp/runner-dir", 1],
      [:run], [:after_enroll, "/tmp/runner-dir-2", 2],
      [:run], [:after_enroll, "/tmp/runner-dir-3", 3],
    ]
    harness.wirings.drop(1).map(&:first) == [
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir", name: "mac1-agent"),
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir-2", name: "mac1-agent-2"),
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir-3", name: "mac1-agent-3"),
    ]

    Cleanup
    harness.remove!
  end

  test "--slots 3 over a one-slot enrollment amends slot 1 in place and adds slots 2 and 3 beside its dir" do
    Given "a host already serving the org with one online agent runner (yesterday's labels), in a dir of its own naming"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "mac-box", agent_id: 42)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac-box"] => Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: STALE_AGENT_LABELS, status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When "growing to three"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "3"]), context: harness.agent_context)

    Then "slot 1 is amended, not re-enrolled; the new slots take slot 1's base (the enrollment's name) and sit beside its dir"
    0 * harness.ui.confirm
    registry.amends == [["d3mlabs", 42, AGENT_LABELS]]
    harness.events == [
      [:converge],
      [:after_enroll, dir, 1],
      [:run], [:after_enroll, "#{dir}-2", 2],
      [:run], [:after_enroll, "#{dir}-3", 3],
    ]
    harness.wirings.drop(1).map(&:first) == [
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "#{dir}-2", name: "mac-box-2"),
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "#{dir}-3", name: "mac-box-3"),
    ]
    harness.torn_down == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "re-running without --slots keeps the slot count: every slot amended, nothing added or retired" do
    Given "two slots, both online with stale labels"
    home = Dir.mktmpdir("operator-home-")
    one = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", agent_id: 2)
    registry = FakeRegistry.new(
      runners: {
        ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-ask"], status: "online"),
        ["d3mlabs", "mac1-2"] => Dev::RunnerRegistry::Runner.new(id: 2, custom_labels: ["ai-ask"], status: "online"),
      },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When "re-running register"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    0 * harness.ui.confirm
    registry.amends.map { |_scope, id, _labels| id } == [1, 2]
    harness.events == [[:converge], [:after_enroll, one, 1], [:after_enroll, two, 2]]
    harness.torn_down == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a smaller --slots lists the surplus slots, asks, and on yes unregisters them — the kept slots are amended as usual" do
    Given "three slots, asked down to one"
    home = Dir.mktmpdir("operator-home-")
    one = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", agent_id: 2)
    three = write_runner(home, "actions-runner-ai-ask-3", scope: "d3mlabs", name: "mac1-3", agent_id: 3)
    runners = %w[mac1 mac1-2 mac1-3].each_with_index.to_h do |name, i|
      [["d3mlabs", name], Dev::RunnerRegistry::Runner.new(id: i + 1, custom_labels: AGENT_LABELS, status: "online")]
    end
    registry = FakeRegistry.new(runners: runners)
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When "shrinking"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "1"]), context: harness.agent_context)

    Then "slots 2 and 3 are torn down; slot 1 stays, labels current"
    1 * harness.ui.confirm("Unregister them?") >> true
    harness.torn_down.map(&:dir) == [two, three]
    harness.enrollments == []
    registry.amends == []
    harness.out.string.include?("2 more slots than asked for")
    harness.out.string.include?("mac1-2 (~/actions-runner-ai-ask-2)")
    File.directory?(one)

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "declining the shrink changes nothing and names the unregister commands" do
    Given "two slots, asked down to one, and an operator who says no"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", agent_id: 2)
    registry = FakeRegistry.new(
      runners: {
        ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-ask"], status: "online"),
        ["d3mlabs", "mac1-2"] => Dev::RunnerRegistry::Runner.new(id: 2, custom_labels: ["ai-ask"], status: "online"),
      },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "1"]), context: harness.agent_context)

    Then
    1 * harness.ui.confirm("Unregister it?") >> false
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::SurplusSlotsError
    error.message.include?("dev runner unregister ~/actions-runner-ai-ask-2")
    harness.torn_down == []
    registry.amends == []
    harness.enrollments == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a gap in the slots is re-filled: slots 1 and 3 enrolled, bare register adds slot 2" do
    Given
    home = Dir.mktmpdir("operator-home-")
    one = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    write_runner(home, "actions-runner-ai-ask-3", scope: "d3mlabs", name: "mac1-3", agent_id: 3)
    registry = FakeRegistry.new(
      runners: {
        ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online"),
        ["d3mlabs", "mac1-3"] => Dev::RunnerRegistry::Runner.new(id: 3, custom_labels: AGENT_LABELS, status: "online"),
      },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    harness.enrollments == [[:run]]
    harness.wirings.last.first == Dev::RunnerSetupConfig.new(role: AGENT, dir: "#{one}-2", name: "mac1-2")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a slot GitHub has lost re-enrolls into its own dir under its own name — its record's pool says whose it is; the rest are amended" do
    Given "two slots whose second runner is gone server-side, its .runner naming the ai-flow pool"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", pool: "ai-flow")
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    0 * harness.ui.confirm
    harness.enrollments == [[:run]]
    harness.wirings.last.first == Dev::RunnerSetupConfig.new(role: AGENT, dir: two, name: "mac1-2")
    harness.torn_down == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  # --- families: two org-scoped label sets on one host (dev#557) ----------

  test "the agent family enrolls beside the orchestrator pool at the same org scope: the pool is neither counted, amended nor retired, and the family is named from its role" do
    Given "the box: ten pool slots under the bare hostname, GitHub knowing them all as online orchestrators"
    home = Dir.mktmpdir("operator-home-")
    registry = FakeRegistry.new(runners: pool_runners(home, count: 10, hostname: "JPSFF"))
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "JPSFF")

    When "registering the agent host with three slots"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "3"]), context: harness.agent_context)

    Then "three fresh slots named <hostname>-agent[-n], the pool untouched"
    0 * harness.ui.confirm
    harness.wirings.drop(1).map(&:first) == [
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir", name: "JPSFF-agent"),
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir-2", name: "JPSFF-agent-2"),
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir-3", name: "JPSFF-agent-3"),
    ]
    harness.events == [
      [:converge],
      [:run], [:after_enroll, "/tmp/runner-dir", 1],
      [:run], [:after_enroll, "/tmp/runner-dir-2", 2],
      [:run], [:after_enroll, "/tmp/runner-dir-3", 3],
    ]
    harness.torn_down == []
    registry.amends == []
    !harness.out.string.include?("more slots than asked for")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "re-running the agent family beside the pool is a no-op on both: its own slots are amended under the names they have, the pool's never named" do
    Given "the pool and a three-slot agent family under the box's pre-role base, all online and current"
    home = Dir.mktmpdir("operator-home-")
    runners = pool_runners(home, count: 10, hostname: "JPSFF")
    %w[JPSFF-ai-ask JPSFF-ai-ask-2 JPSFF-ai-ask-3].each_with_index do |name, i|
      write_runner(home, "actions-runner-ai-ask#{"-#{i + 1}" if i.positive?}", scope: "d3mlabs", name: name, agent_id: 100 + i, pool: "ai-flow")
      runners[["d3mlabs", name]] = Dev::RunnerRegistry::Runner.new(id: 100 + i, custom_labels: AGENT_LABELS, status: "online")
    end
    registry = FakeRegistry.new(runners: runners)
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "JPSFF")

    When "re-running without --slots"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "three after_enrolls, nothing run, nothing torn down, no surplus"
    0 * harness.ui.confirm
    harness.events.map(&:first) == [:converge, :after_enroll, :after_enroll, :after_enroll]
    harness.torn_down == []
    registry.amends == []
    !harness.out.string.include?("more slots than asked for")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "the reverse order: the pool enrolls beside an agent family holding the hostname, named from its role, and a smaller --slots never counts the family's slots as surplus" do
    Given "a two-slot agent family under the bare hostname"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", agent_id: 2)
    registry = FakeRegistry.new(
      runners: {
        ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online"),
        ["d3mlabs", "mac1-2"] => Dev::RunnerRegistry::Runner.new(id: 2, custom_labels: AGENT_LABELS, status: "online"),
      },
      groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "mac1")

    When "enrolling a one-slot pool"
    harness.command.call(args: parsed_args(harness.command, ["--role", "orchestrator", "--slots", "1"]), context: harness.agent_context)

    Then
    0 * harness.ui.confirm
    harness.wirings.last.first == Dev::RunnerSetupConfig.new(role: ORCHESTRATOR, dir: "/tmp/runner-dir", name: "mac1-orchestrator")
    harness.events == [[:converge], [:run]]
    harness.torn_down == []
    registry.amends == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a pool slot GitHub has lost is still the pool's — its .runner record names the pool — not a stranger for the agent family to retire" do
    Given "the pool with one slot gone server-side, and no agent family yet"
    home = Dir.mktmpdir("operator-home-")
    runners = pool_runners(home, count: 3, hostname: "JPSFF")
    runners.delete(["d3mlabs", "JPSFF-3"])
    registry = FakeRegistry.new(runners: runners)
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "JPSFF")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "one fresh agent slot under its role's name; nothing retired"
    0 * harness.ui.confirm
    harness.wirings.last.first == Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir", name: "JPSFF-agent")
    harness.torn_down == []
    !harness.out.string.include?("none of this host's slots")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "an enrollment at the scope that is none of this host's slots — another name — is superseded like a leftover: listed, asked about, retired, then the slots enroll fresh" do
    Given "one of this host's slots and an enrollment under a name that is nobody's slot"
    home = Dir.mktmpdir("operator-home-")
    mine = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    other = write_runner(home, "actions-runner-old", scope: "d3mlabs", name: "old-box", agent_id: 9)
    registry = FakeRegistry.new(
      runners: {
        ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-ask"], status: "online"),
        ["d3mlabs", "old-box"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["ai-ask"], status: "online"),
      },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "mac1")

    When "registering as mac1 with two slots"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--name", "mac1", "--slots", "2"]), context: harness.agent_context)

    Then
    1 * harness.ui.confirm("Unregister these and enroll fresh?") >> true
    harness.torn_down.map(&:dir).sort == [mine, other].sort
    harness.out.string.include?("an enrollment named 'old-box' that is none of this host's slots")
    harness.enrollments == [[:run], [:run]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  # --- never steal a registration (dev#565) --------------------------------

  test "a fresh family at a scope where GitHub holds its role's name for another registration — no dir of this host's — refuses, naming the holder, and changes nothing: --replace would have taken the registration over" do
    Given "GitHub listing an online runner under this host's agent name at the org (another box with this hostname), and no local enrollment at all"
    registry = FakeRegistry.new(runners: { ["d3mlabs", "JPSFF-agent"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") })
    harness = build_harness(registry: registry, scope: "d3mlabs", hostname: "JPSFF")

    When "registering the agent host"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "refused with the holder's labels and status and the way beside it; nothing enrolled, amended or torn down"
    0 * harness.ui.confirm
    raises Dev::Cli::Builtins::RunnerRegisterCommand::RegistrationHeldError
    harness.ui.rows.include?([:note, "{{x}} 'JPSFF-agent' at d3mlabs is registered by another family (labels: ai-orchestrator, online) — pass --name to enroll beside it", 0])
    harness.enrollments == []
    harness.torn_down == []
    registry.amends == []

    Cleanup
    harness.remove!
  end

  test "--name asking for a name the other family on this host holds is refused the same way — the pool's slot is never replaced, and no slot enrolls" do
    Given "the box's pool under the bare hostname, and an agent family asked to take that name with two slots"
    home = Dir.mktmpdir("operator-home-")
    registry = FakeRegistry.new(runners: pool_runners(home, count: 2, hostname: "JPSFF"))
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "JPSFF")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--name", "JPSFF", "--slots", "2"]), context: harness.agent_context)

    Then "the refusal names the pool's registration; the contract converged (host facts, not enrollment) but neither slot ran"
    0 * harness.ui.confirm
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::RegistrationHeldError
    error.message.include?("'JPSFF' at d3mlabs")
    harness.out.string.include?("'JPSFF' at d3mlabs is registered by another family (labels: ai-orchestrator, online) — pass --name to enroll beside it")
    harness.events == [[:converge]]
    harness.torn_down == []
    registry.amends == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "re-enrolling a family's own slot — GitHub still listing its name — passes --replace: the only registration register ever takes over" do
    Given "this family's one slot, offline on GitHub under the hostname, so register retires it and enrolls fresh under the same name"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    registry = FakeRegistry.new(
      runners: { ["JPDuchesne/snappy", "JPSFF"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "offline") },
    )
    harness = build_harness(home: home, registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy", hostname: "JPSFF")

    When
    harness.command.call(args: parsed_args(harness.command, ["--yes"]), context: harness.build_context(name: "snappy"))

    Then "torn down, then enrolled with --replace under its own name"
    harness.torn_down.map(&:dir) == [dir]
    harness.events == [[:run]]
    harness.wirings.last.first == Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["snappy"]), dir: "/tmp/runner-dir", name: "JPSFF", replace: true)

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "own is the registration, not the name: a local enrollment whose .runner id is not the id GitHub holds under that name is another machine's look-alike — refused, the stale dir named, nothing replaced" do
    Given "this host's dir for 'mac1-agent' records id 42; GitHub's 'mac1-agent' is id 77 — another host with the same hostname enrolled after this registration was lost"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 42)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 77, custom_labels: AGENT_LABELS, status: "offline") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "mac1")

    When "re-registering here (GitHub lists the name offline, so the family looks like its own superseded slot)"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--yes"]), context: harness.agent_context)

    Then "refused before anything is torn down or enrolled; the message says the local record is stale and how to clear it"
    0 * harness.ui.confirm
    raises Dev::Cli::Builtins::RunnerRegisterCommand::RegistrationHeldError
    harness.out.string.include?("'mac1' at d3mlabs is registered by another host under this family's name")
    harness.out.string.include?("this host's #{Dev::RunnerDiscovery.read(dir, home: home).display_dir} records a registration GitHub no longer holds — dev runner unregister it, then re-run")
    harness.torn_down == []
    harness.enrollments == []
    registry.amends == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "--dir over this host's own configured dir whose name GitHub holds re-enrolls with --replace: the dir's own record is the family, discovery or not" do
    Given "an operator-picked dir already enrolled as 'box' (id 5), which GitHub lists under that name with the same id"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-heavy", scope: "d3mlabs", name: "box", agent_id: 5)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "box"] => Dev::RunnerRegistry::Runner.new(id: 5, custom_labels: ["ai-build"], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "box")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-build", "--dir", dir]), context: harness.projectless_context)

    Then "the full enrollment runs there with --replace; no refusal, no amend"
    harness.events == [[:run]]
    harness.wirings.map(&:first).last.replace == true
    registry.amends == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "--dir over this host's configured dir whose name GitHub now holds under another id is refused like any other collision" do
    Given "the dir records id 5; GitHub's 'box' is id 6"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-heavy", scope: "d3mlabs", name: "box", agent_id: 5)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "box"] => Dev::RunnerRegistry::Runner.new(id: 6, custom_labels: ["ai-build"], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", hostname: "box")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-build", "--dir", dir]), context: harness.projectless_context)

    Then
    raises Dev::Cli::Builtins::RunnerRegisterCommand::RegistrationHeldError
    harness.events == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a name nothing holds at the scope enrolls without --replace, slot 1 and the slots beside it alike" do
    Given "a fresh org scope"
    harness = build_harness(scope: "d3mlabs", hostname: "mac1")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "2"]), context: harness.agent_context)

    Then
    harness.enrollments == [[:run], [:run]]
    harness.wirings.drop(1).map { |config, _repo, _org| config.replace } == [false, false]

    Cleanup
    harness.remove!
  end

  test "--name with --slots names every slot from it — <name>, <name>-2 — never two slots under one name" do
    Given "a fresh org scope and a name of the operator's choosing"
    harness = build_harness(scope: "d3mlabs", hostname: "mac1")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--name", "agents", "--slots", "2"]), context: harness.agent_context)

    Then "slot 1 is the plain config under the name; slot 2 is named and placed from it"
    labels = AGENT_LABELS.join(",")
    harness.wirings.map(&:first) == [
      Dev::RunnerSetupConfig.new(role: AGENT, name: "agents"),
      Dev::RunnerSetupConfig.new(role: AGENT, dir: "/tmp/runner-dir-2", name: "agents-2"),
    ]

    Cleanup
    harness.remove!
  end

  test "--slots #{raw.inspect} is refused before anything converges" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", raw]), context: harness.agent_context)

    Then
    error = raises ArgumentError
    error.message.include?("--slots")
    harness.events == []

    Cleanup
    harness.remove!

    Where
    raw
    "0"
    "-1"
    "two"
    "1.5"
  end

  test "--dir with more than one slot is a contradiction: every slot is its own dir" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "2", "--dir", "~/x"]), context: harness.agent_context)

    Then
    error = raises ArgumentError
    error.message.include?("--dir")
    harness.wirings == []

    Cleanup
    harness.remove!
  end

  # --- runner groups: who may use the slots (dev#470) --------------------

  AI_FLOW_SET = AGENT_LABELS.join(",")

  test "a role's group: names the fleet's group: register hands it to config.sh as the org has it, pins nothing, and admits the checkout's repo" do
    Given "an org with the fleet's pinned ai-flow group, registering from the cellbound checkout"
    registry = FakeRegistry.new
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/cellbound")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "no group written but the selection: the slot's config names the group, the repo is selected into it (private: no public flag)"
    registry.group_writes == [[:select, "d3mlabs", FakeRegistry::AI_FLOW_GROUP_ID, ["d3mlabs/cellbound".sum]]]
    harness.wirings.first.first == Dev::RunnerSetupConfig.new(role: self.class.agent_at("d3mlabs/cellbound"))
    !harness.out.string.include?("Creating runner group")
    harness.out.string.include?("Admitting d3mlabs/cellbound to group 'ai-flow'")

    Cleanup
    harness.remove!
  end

  test "a role's group: the org lacks is refused by name before anything enrolls — a group is its owner's to make, never register's from a role" do
    Given "an org where the fleet made no group yet"
    registry = FakeRegistry.new(fleet: false)
    harness = build_harness(registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "refused after the host step, before any slot: nothing written to any group, nothing enrolled"
    error = raises Dev::RunnerGroups::NoSuchGroupError
    error.message.include?("d3mlabs has no runner group named 'ai-flow'")
    registry.group_writes == []
    harness.events == [[:converge]]
    harness.registrations == []

    Cleanup
    harness.remove!
  end

  test "a --labels subset of the agent vocabulary is a custom set, not the alias: Default group, no identity, no warning" do
    Given
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) })
    harness = build_harness(registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-build"]), context: harness.projectless_context)

    Then
    harness.wirings.first.first.group.nil?
    registry.group_writes == []
    harness.identities == []
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("alias") }

    Cleanup
    harness.remove!
  end

  test "an existing ai-flow group is joined as the org has it: pinned and already seeing the repo, nothing is written; unpinned and open, nothing is healed — what the group pins is the fleet's, not the role's" do
    Given "two orgs' worth of state: a pinned group already seeing the checkout's repo, and one the console opened to every repo and unpinned"
    already = [Dev::RunnerRegistry::GroupRepository.new(id: 100, full_name: "d3mlabs/cellbound-3d")]
    sound = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) }, selections: { ["d3mlabs", 7] => already })
    drifted = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: false, visibility: "all") })
    sound_harness = build_harness(registry: sound, scope: "d3mlabs")
    drifted_harness = build_harness(registry: drifted, scope: "d3mlabs")

    When
    sound_harness.command.call(args: parsed_args(sound_harness.command, ["--role", "agent"]), context: sound_harness.agent_context)
    drifted_harness.command.call(args: parsed_args(drifted_harness.command, ["--role", "agent"]), context: drifted_harness.agent_context)

    Then "neither group is written: the open one needs no selection, and its pins are not register's to set"
    sound.group_writes == []
    drifted.group_writes == []
    !drifted_harness.out.string.include?("drifted")
    drifted_harness.out.string.include?("may use group 'ai-flow' (open to every repo at d3mlabs)")

    Cleanup
    sound_harness.remove!
    drifted_harness.remove!
  end

  test "an amended slot sitting in another group is moved into the ai-flow group; one already there is not touched" do
    Given "one slot in Default, growing to two; the ai-flow group already sees the checkout's repo"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", agent_id: 1)
    default = FakeRegistry.group(id: 1, name: "Default", visibility: "all")
    ai_flow = FakeRegistry.group(id: 7, name: "ai-flow", pinned: true)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") },
      groups: { ["d3mlabs", "ai-flow"] => ai_flow },
      placements: { ["d3mlabs", 1] => default },
      selections: { ["d3mlabs", 7] => [Dev::RunnerRegistry::GroupRepository.new(id: 100, full_name: "d3mlabs/cellbound-3d")] },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "2"]), context: harness.agent_context)

    Then "slot 1 moved; slot 2's config carries the group for config.sh --runnergroup"
    registry.group_writes == [[:place, "d3mlabs", 7, 1]]
    harness.wirings.last.first == Dev::RunnerSetupConfig.new(role: AGENT, dir: "#{dir}-2", name: "mac1-2")
    harness.out.string.include?("Moving runner 1 into group 'ai-flow' from 'Default'")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "the repo an org registration admits is the declaring project's, derived like the org and the label; one already selected (whatever its case) is a no-op" do
    Given
    ai_flow = FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: self.class.pins_at("d3mlabs/cellbound"))
    registry = FakeRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => ai_flow },
      selections: { ["d3mlabs", 7] => [Dev::RunnerRegistry::GroupRepository.new(id: 100, full_name: "d3mlabs/Cellbound")] },
    )
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/cellbound")

    When "registering the agent pool from the cellbound checkout"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    registry.group_writes == []
    harness.out.string.include?("✓ d3mlabs/cellbound may use group 'ai-flow'")

    Cleanup
    harness.remove!
  end

  # plans#95: admission of any repo but the declaring project is `dev
  # runner grant`'s; the registration spelling that did it is refused
  # naming the grant.
  test "--org beside --repo is refused naming `dev runner grant` — #{what} — before any login is probed or anything converges" do
    Given
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) })
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    harness = build_harness(registry: registry, scope: "d3mlabs", role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, words), context: context.call(harness))

    Then "refused with the remedy; nothing admitted, nothing enrolled"
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::ScopeContradictionError
    error.message.include?(remedy)
    registry.group_writes == []
    harness.wirings == []
    harness.events == []
    harness.factory_uis == []

    Cleanup
    harness.remove!

    Where
    what                                | words                                                                              | context                                     | remedy
    "a role from its checkout"          | ["--org", "--role", "agent", "--repo", "d3mlabs/homebrew-d3mlabs"]                 | ->(harness) { harness.agent_context }       | "dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/cellbound-3d:agent"
    "a role by address, no checkout"    | ["--org", "--role", "d3mlabs/ai-flow:agent", "--repo", "d3mlabs/homebrew-d3mlabs"] | ->(harness) { harness.projectless_context } | "dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent"
    "a human's pool"                    | ["--org", "--labels", "ue-engine", "--repo", "d3mlabs/unreal-engine"]              | ->(harness) { harness.projectless_context } | "dev runner grant d3mlabs/unreal-engine d3mlabs:Default"
    "a human's pool in a named group"   | ["--org", "--labels", "ue-engine", "--group", "ue-hosted", "--repo", "d3mlabs/unreal-engine"] | ->(harness) { harness.projectless_context } | "dev runner grant d3mlabs/unreal-engine d3mlabs:ue-hosted"
  end

  test "a public repo admitted to the pinned ai-flow group turns on allows_public_repositories first — the pin is what makes that safe" do
    Given
    ai_flow = FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: self.class.pins_at("d3mlabs/dev"))
    registry = FakeRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => ai_flow },
      repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") },
    )
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/dev")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    registry.group_writes == [[:update, "d3mlabs", 7, nil, true, self.class.pins_at("d3mlabs/dev")], [:select, "d3mlabs", 7, [100]]]

    Cleanup
    harness.remove!
  end

  test "the invariant holds for a human's group too: a build host for a public repo reaches it through any workflow, so the role's reach refuses before anything enrolls" do
    Given "ue-hosted, unpinned and selected, registered for from the public dev checkout"
    registry = FakeRegistry.new(
      groups: { ["d3mlabs", "ue-hosted"] => FakeRegistry.group(id: 3, name: "ue-hosted", pinned: false) },
      repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") },
    )
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/dev")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ue-engine", "--group", "ue-hosted"]), context: harness.projectless_context)

    Then
    error = raises Dev::Reach::ExposedError
    error.message.include?("YAML could land on this host")
    registry.group_writes == []
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "a role without a group from a user-account repo's checkout registers at the repo: no org pre-flight, no group, the setup wired repo-scoped" do
    Given "snappy, owned by a user, declaring an ungrouped ue-farm; any org-level probe at that owner would be refused"
    snappy = Dev::RunnerRegistry::Repository.new(id: 100, full_name: "JPDuchesne/snappy", visibility: "private", owner_type: "User")
    registry = FakeRegistry.new(repositories: { "JPDuchesne/snappy" => snappy }, refused: ["JPDuchesne"])
    harness = build_harness(registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy")
    context = harness.build_context(name: "snappy", runner_roles: { "ue-farm" => FARM })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then "repo scope, the role's labels and identity, no group for config.sh, nothing written to any group"
    config, _repo, org, _as, _ui = harness.wirings.last
    org == false
    config.role == FARM.bind(repo: "JPDuchesne/snappy", version: nil)
    config.group.nil?
    registry.group_writes == []
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]

    Cleanup
    harness.remove!
  end

  test "a grouped role declared by a user-account repo is refused before anything converges: the declaration names a group no user account can hold, and the scope is the declaration's" do
    Given "snappy, owned by a user, declaring ai-flow's grouped agent as its own"
    snappy = Dev::RunnerRegistry::Repository.new(id: 100, full_name: "JPDuchesne/snappy", visibility: "private", owner_type: "User")
    registry = FakeRegistry.new(repositories: { "JPDuchesne/snappy" => snappy }, refused: ["JPDuchesne"])
    harness = build_harness(registry: registry, scope: "JPDuchesne", repo: "JPDuchesne/snappy")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::UserAccountGroupError
    error.message.include?("JPDuchesne is a user account: it has no runner groups to hold 'ai-flow'")
    error.message.include?("declare the role without group:")
    error.message.include?("move the repo into an organization")
    registry.group_writes == []
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
  end

  test "--org on a user-account repo is refused before anything converges: a user has no runner groups, so the registration can only be the repo's" do
    Given
    snappy = Dev::RunnerRegistry::Repository.new(id: 100, full_name: "JPDuchesne/snappy", visibility: "private", owner_type: "User")
    harness = build_harness(registry: FakeRegistry.new(repositories: { "JPDuchesne/snappy" => snappy }), scope: "JPDuchesne", repo: "JPDuchesne/snappy")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-orchestrator"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::ScopeContradictionError
    error.message.include?("JPDuchesne is a user account")
    error.message.include?("drop --org")
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
  end

  test "--role <declared> without --org from an org repo's checkout registers at the repo: no org probe, no group converged, the setup wired repo-scoped, the declared identity converged" do
    Given "cellbound-3d declares ue-farm and keeps a slot of its own on this host; the org probe would be refused if made"
    registry = FakeRegistry.new(refused: ["d3mlabs"])
    harness = build_harness(registry: registry, scope: "d3mlabs/cellbound-3d", repo: "d3mlabs/cellbound-3d")
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => FARM })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then
    config, _repo, org, _as, _ui = harness.wirings.last
    org == false
    config.role == FARM.bind(repo: "d3mlabs/cellbound-3d", version: nil)
    registry.group_writes == []
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]

    Cleanup
    harness.remove!
  end

  # --- a role referenced from another project (dev#701) -------------------------

  test "--role <referenced> from the referencing checkout enrolls this repo's lane: the role read at the address the reference aliases at the series the lock pins ai-flow at, repo-scoped, no group, its identity converged, the record naming the address, the tag read and the version there" do
    Given "cellbound-3d references ai-flow's agent role and its lock pins ai-flow 2.4.1; the org probe would be refused if made"
    registry = FakeRegistry.new(refused: ["d3mlabs"])
    loader = FakeRoleAddressLoader.new(AGENT_AT_V2 => ADDRESSED_AGENT_AT_V2)
    harness = build_harness(registry: registry, scope: "d3mlabs/cellbound-3d", repo: "d3mlabs/cellbound-3d", pins: [AI_FLOW_PIN], role_address_loader: loader)
    root = declaring_checkout(version: "0.1.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "agent" => AGENT_REFERENCE })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: context)

    Then "the reference was read at v2, the lock's series; the slot is this repo's, in the referenced shape (no group converged); the retired hook is cleaned as for any role; the declaring project's job identity is converged here"
    loader.loads == [AGENT_AT_V2]
    config, _repo, org, _as, _ui = harness.wirings.last
    org == false
    config.role == REFERENCED_AGENT
    config.role.group.nil?
    registry.group_writes == []
    harness.hook_removals == ["/tmp/runner-dir"]
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]
    harness.registrations == [["/tmp/runner-dir", Dev::SlotRegistration.new(
      checkout: root, repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: Dev::Version.current, role_address: AGENT_ADDRESS, role_ref: "v2", role_version: "2.4.1",
    )]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "a referenced role's slots are named from the role, <host>-agent then -<n>, as a declared one's are" do
    Given
    loader = FakeRoleAddressLoader.new(AGENT_AT_V2 => ADDRESSED_AGENT_AT_V2)
    harness = build_harness(pins: [AI_FLOW_PIN], role_address_loader: loader, hostname: "mac1")
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "agent" => AGENT_REFERENCE })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--slots", "2"]), context: context)

    Then
    harness.wirings.drop(1).map(&:first) == [
      Dev::RunnerSetupConfig.new(role: REFERENCED_AGENT, dir: "/tmp/runner-dir", name: "mac1-agent"),
      Dev::RunnerSetupConfig.new(role: REFERENCED_AGENT, dir: "/tmp/runner-dir-2", name: "mac1-agent-2"),
    ]

    Cleanup
    harness.remove!
  end

  test "--org with a referenced role is refused before anything converges: a reference is this repo's lane (the bare form), the org pool is its owner's by address, and access to it is grant's" do
    Given
    loader = FakeRoleAddressLoader.new(AGENT_AT_V2 => ADDRESSED_AGENT_AT_V2)
    harness = build_harness(scope: "d3mlabs", pins: [AI_FLOW_PIN], role_address_loader: loader)
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "agent" => AGENT_REFERENCE })

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--role", "agent"]), context: context)

    Then
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::ScopeContradictionError
    error.message.include?("runner role 'agent' is referenced from d3mlabs/ai-flow")
    error.message.include?("this repo's own lane (`dev runner register --role agent`)")
    error.message.include?("registered by address (`dev runner register --role d3mlabs/ai-flow:agent`, from any directory)")
    error.message.include?("`dev runner grant <owner/repo> --role d3mlabs/ai-flow:agent`")
    error.message.include?("drop --org")
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
  end

  test "--group beside a referenced role is refused: a lane joins no runner group" do
    Given
    loader = FakeRoleAddressLoader.new(AGENT_AT_V2 => ADDRESSED_AGENT_AT_V2)
    harness = build_harness(pins: [AI_FLOW_PIN], role_address_loader: loader)
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "agent" => AGENT_REFERENCE })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--group", "ai-flow"]), context: context)

    Then
    error = raises ArgumentError
    error.message.include?("the agent role sits in no runner group")
    error.message.include?("drop --group ai-flow")
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "a referenced role the declaring project does not declare at the lock's series tag is refused with the loader's reason, nothing enrolled" do
    Given "the real loader over a gh answering ai-flow's VERSION and a dev.yml without the role"
    gh = Class.new(Dev::RunnerSetup::Executor) do
      def capture(*argv, chdir: nil, stdin: nil, env: {})
        argv.last.end_with?("/VERSION") ? ["2.4.1\n", "", true] : ["runner_roles:\n  farm:\n    labels: [ue]\n", "", true]
      end
    end.new
    loader = Dev::Cli::RoleAddressLoader.new(executor: gh, parser: Dev::Cli::RunnerRoleParser.new)
    harness = build_harness(pins: [AI_FLOW_PIN], role_address_loader: loader)
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "agent" => AGENT_REFERENCE })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: context)

    Then
    error = raises Dev::Cli::RoleAddressLoader::NotDeclaredError
    error.message.include?("d3mlabs/ai-flow's dev.yml at v2 declares no runner role 'agent'")
    harness.events == []

    Cleanup
    harness.remove!
  end

  # --- a role by address (plans#95) -------------------------------------------

  test "--role owner/repo:name outside any checkout: the role read at its series tag, bound to the address's repo, enrolled at that repo's org in its group — the scope the declaration fixes; the record names the address and the tag" do
    Given "no checkout; a gh that must not be asked for one; ai-flow's agent read at v2"
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2"]) })
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    harness = build_harness(registry: registry, scope: "d3mlabs", repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/ai-flow:agent", "--slots", "2"]), context: harness.projectless_context)

    Then "the address's repo is the registration's; the role is ai-flow's own, bound at 2.4.1, its group the org's as it is; two slots named from the role; ai-flow admitted to its group"
    loader.loads == [AGENT_ADDRESS]
    expected_role = AI_FLOW_AGENT_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1")
    harness.wirings.first.first.role == expected_role
    harness.wirings.first.first.role.group == Dev::RunnerGroupContract.new(name: "ai-flow")
    harness.wirings.map { |wiring| wiring[2] }.uniq == [true]
    harness.wirings.drop(1).map { |wiring| wiring.first.name } == ["mac1-agent", "mac1-agent-2"]
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    registry.group_writes == [[:select, "d3mlabs", 7, ["d3mlabs/ai-flow".sum]]]
    harness.registrations.map(&:last).uniq == [Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "d3mlabs/ai-flow:agent", repo_given: false,
      confined_as: "ai-agent", dev_version: Dev::Version.current, role_address: AGENT_ADDRESS, role_ref: "v2", role_version: "2.4.1",
    )]

    Cleanup
    harness.remove!
  end

  test "a role still declaring its group registers as declared, with the one-release notice naming the fleet's pools file — #{where}" do
    Given
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2"]) })
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    harness = build_harness(registry: registry, scope: scope, repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, argv), context: harness.projectless_context)

    Then "the notice is printed once, before the work, whichever scope the slots land at"
    harness.ui.rows.first == [:note, "{{!}} runner role 'agent' declares `group: ai-flow` — a role says what its jobs need (labels, " \
                                     "confined); where its slots go, the group and its visibility, is the fleet owner's, declared in the fleet " \
                                     "repo's pools file (plans#105); read from the role for one release", 0]
    harness.ui.rows.count { |kind, text, _depth| kind == :note && text.include?("pools file") } == 1

    Cleanup
    harness.remove!

    Where
    where                   | scope             | argv
    "the pool at the org"   | "d3mlabs"         | ["--role", "d3mlabs/ai-flow:agent"]
    "a lane at a repo"      | "d3mlabs/snappy"  | ["--role", "d3mlabs/ai-flow:agent", "--repo", "d3mlabs/snappy"]
  end

  test "--role <project>:<name> — the pinned form — is refused naming the repo form: the runner verbs read a role from its project's dev.yml" do
    Given
    loader = FakeRoleAddressLoader.new({})
    harness = build_harness(repo_resolver: ->(_override) { raise("gh was asked") }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ai-flow:agent@1.3.0"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::RoleResolver::PinnedRoleError
    error.message.include?("--role ai-flow:agent@1.3.0 names runner role 'agent' in ai-flow's pinned roles archive")
    error.message.include?("--role owner/ai-flow:agent")
    loader.loads == []
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "--role owner/repo:name@ref reads the declaration at that ref; the record keeps the address as typed and the ref read apart" do
    Given "ai-flow's agent read at main, a 3.0.0 not yet released"
    at_main = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent@main")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: at_main, repo: at_main.repo, ref: "main", version: "3.0.0", declaration: AI_FLOW_AGENT_DECLARATION)
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v3"]) })
    loader = FakeRoleAddressLoader.new(at_main => read)
    harness = build_harness(registry: registry, scope: "d3mlabs", repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/ai-flow:agent@main"]), context: harness.projectless_context)

    Then
    loader.loads == [at_main]
    harness.wirings.first.first.role.version == "3.0.0"
    harness.registrations.map(&:last) == [Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "d3mlabs/ai-flow:agent@main", repo_given: false,
      confined_as: "ai-agent", dev_version: Dev::Version.current, role_address: AGENT_ADDRESS, role_ref: "main", role_version: "3.0.0",
    )]

    Cleanup
    harness.remove!
  end

  test "--role <address> inside a checkout that declares nothing registers the same org pool: the scope is the declaration's, the checkout is only where the command ran, the declaring repo is the registration's" do
    Given "cellbound-3d's checkout, declaring nothing; a gh that answers only the checkout's own repo"
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2"]) })
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    asked = []
    harness = build_harness(registry: registry, scope: "d3mlabs", role_address_loader: loader, repo_resolver: ->(override) {
      asked << override
      override || "d3mlabs/cellbound-3d"
    })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/ai-flow:agent"]), context: harness.build_context(name: "Cellbound3D"))

    Then "at the org, in the group, the role bound to ai-flow; ai-flow admitted, not the checkout's repo; gh asked nothing of the checkout; the record keeps the checkout"
    config, _repo, org, _as, _ui = harness.wirings.last
    org == true
    config.role == AI_FLOW_AGENT_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1")
    config.group == "ai-flow"
    config.name == "mac1-agent"
    registry.group_writes == [[:select, "d3mlabs", 7, ["d3mlabs/ai-flow".sum]]]
    asked == ["d3mlabs/ai-flow"]
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.registrations.map(&:last) == [Dev::SlotRegistration.new(
      checkout: "/tmp/runner-test", repo: "d3mlabs/ai-flow", org: true, role: "d3mlabs/ai-flow:agent", repo_given: false,
      confined_as: "ai-agent", dev_version: Dev::Version.current, role_address: AGENT_ADDRESS, role_ref: "v2", role_version: "2.4.1",
    )]

    Cleanup
    harness.remove!
  end

  test "--role <address> --repo a/b is a/b's own lane in the role's shape: repo-scoped, no group, the role still the address's project's — the fallback for a repo that declares nothing" do
    Given "the org probe would be refused if made"
    registry = FakeRegistry.new(refused: ["d3mlabs"])
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    harness = build_harness(registry: registry, scope: "d3mlabs/snappy", repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/ai-flow:agent", "--repo", "d3mlabs/snappy"]), context: harness.projectless_context)

    Then
    config, repo, org, _as, _ui = harness.wirings.last
    repo == "d3mlabs/snappy"
    org == false
    config.role == AI_FLOW_AGENT_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1").at_repo_scope
    registry.group_writes == []
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("implied") }
    harness.registrations.map(&:last) == [Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/snappy", org: false, role: "d3mlabs/ai-flow:agent", repo_given: true,
      confined_as: "ai-agent", dev_version: Dev::Version.current, role_address: AGENT_ADDRESS, role_ref: "v2", role_version: "2.4.1",
    )]

    Cleanup
    harness.remove!
  end

  test "an address whose role has no group registers at the address's repo from outside a checkout: nothing fixes an org slot's reach" do
    Given "the org probe would be refused if made"
    farm_address = Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: farm_address, repo: farm_address.repo, ref: "v2", version: "2.3.0", declaration: FARM)
    registry = FakeRegistry.new(refused: ["d3mlabs"])
    harness = build_harness(registry: registry, scope: "d3mlabs/cellbound-3d", repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: FakeRoleAddressLoader.new(farm_address => read))

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/cellbound-3d:ue-farm"]), context: harness.projectless_context)

    Then "repo-scoped at the address's repo — the setup is told it, gh is asked for no checkout — the role bound at the address"
    config, setup_repo, org, _as, _ui = harness.wirings.last
    setup_repo == "d3mlabs/cellbound-3d"
    org == false
    config.role == FARM.bind(repo: "d3mlabs/cellbound-3d", version: "2.3.0")
    registry.group_writes == []
    harness.registrations.map(&:last).map(&:repo) == ["d3mlabs/cellbound-3d"]

    Cleanup
    harness.remove!
  end

  test "--org with an address whose role has no group is refused like a checkout's: org scope needs the role's group" do
    Given
    farm_address = Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: farm_address, repo: farm_address.repo, ref: "v2", version: "2.3.0", declaration: FARM)
    harness = build_harness(scope: "d3mlabs", repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: FakeRoleAddressLoader.new(farm_address => read))

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--role", "d3mlabs/cellbound-3d:ue-farm"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::ScopeContradictionError
    error.message.include?("runner role 'ue-farm' is its repo's")
    error.message.include?("drop --org")
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "a --role that names a repo but is not an address is refused naming the grammar, before gh or the loader is asked — #{text.inspect}" do
    Given
    harness = build_harness(repo_resolver: ->(_override) { raise "gh asked" })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", text]), context: harness.projectless_context)

    Then
    error = raises Dev::RunnerRole::Address::MalformedAddressError
    error.message.include?("is not a role address — owner/repo:name, optionally @ref")
    harness.references.loads == []
    harness.events == []

    Cleanup
    harness.remove!

    Where
    text                    | _
    "d3mlabs/ai-flow"       | nil
    "d3mlabs/:agent"        | nil
    "d3mlabs/ai-flow:"      | nil
  end

  test "the loader's refusals of an address — #{what} — reach the boundary, nothing enrolled" do
    Given
    loader = FakeRoleAddressLoader.new({})
    loader.define_singleton_method(:load) { |_address| raise error_class, "refused" }
    harness = build_harness(scope: "d3mlabs", repo_resolver: ->(override) { override || raise("no checkout") }, role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    raises error_class
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!

    Where
    what                        | error_class
    "no series tag to read at"  | Dev::Cli::RoleAddressLoader::NoSeriesError
    "dev.yml unreadable"        | Dev::Cli::RoleAddressLoader::QueryError
    "the role not declared"     | Dev::Cli::RoleAddressLoader::NotDeclaredError
  end

  # plans#95: a public repo reaches a role through its org pool alone, so
  # the refusal of its lane names the grant that admits it — by address,
  # from anywhere — rather than the scope rules a build host's does.
  test "a lane at a public repo is refused naming `dev runner grant` by address — #{what}" do
    Given "dev, public; ai-flow's agent read at its address"
    dev = Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public")
    loader = FakeRoleAddressLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    registry = FakeRegistry.new(repositories: { "d3mlabs/dev" => dev }, refused: ["d3mlabs"])
    harness = build_harness(registry: registry, scope: "d3mlabs/dev", repo: "d3mlabs/dev", role_address_loader: loader)

    When
    harness.command.call(args: parsed_args(harness.command, argv), context: context.call(harness))

    Then
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::PublicLaneError
    error.message.include?("d3mlabs/dev is public")
    error.message.include?("`dev runner grant d3mlabs/dev --role d3mlabs/ai-flow:agent`")
    error.message.include?("docs/runners.md#scope")
    registry.group_writes == []
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!

    Where
    what                                                  | argv                                                          | context
    "a referenced role from the public repo's checkout"   | ["--role", "agent"]                                           | ->(harness) { harness.build_context(name: "dev", runner_roles: { "agent" => AGENT_REFERENCE }) }
    "a role by address with --repo, no checkout"          | ["--role", "d3mlabs/ai-flow:agent", "--repo", "d3mlabs/dev"]  | ->(harness) { harness.projectless_context }
  end

  test "a role without a group at a public repo has no pool to grant: the refusal is the reach's, naming the scope rules" do
    Given "cellbound-3d, public, declaring the ungrouped ue-farm"
    cellbound = Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/cellbound-3d", visibility: "public")
    harness = build_harness(registry: FakeRegistry.new(repositories: { "d3mlabs/cellbound-3d" => cellbound }), scope: "d3mlabs/cellbound-3d", repo: "d3mlabs/cellbound-3d")
    context = harness.build_context(name: "cellbound-3d", runner_roles: { "ue-farm" => FARM })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then
    error = raises Dev::Reach::ExposedError
    error.message.include?("d3mlabs/cellbound-3d is public")
    error.message.include?("docs/runners.md#scope")
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "a grouped role declared by a public repo registers at the org in its pinned group: the declaration's scope is what makes a public repo's role safe" do
    Given "dev, public, declaring the grouped agent role itself"
    dev = Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public")
    registry = FakeRegistry.new(repositories: { "d3mlabs/dev" => dev }, groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true, pins: self.class.pins_at("d3mlabs/dev"), allows_public: true) })
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/dev")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    harness.wirings.first[2] == true
    harness.wirings.first.first.role == self.class.agent_at("d3mlabs/dev")
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]

    Cleanup
    harness.remove!
  end

  test "a public repo's own build host is refused the same way: bare register in a public checkout enrolls nothing" do
    Given
    registry = FakeRegistry.new(repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") })
    harness = build_harness(registry: registry, scope: "d3mlabs/dev", repo: "d3mlabs/dev")

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "dev"))

    Then
    error = raises Dev::Reach::ExposedError
    error.message.include?("d3mlabs/dev is public")
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "--group names a human's group for a custom pool: it must exist, and the checkout's repo is admitted to it" do
    Given
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ue-hosted"] => FakeRegistry.group(id: 3, name: "ue-hosted") })
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/unreal-engine")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ue-engine", "--group", "ue-hosted"]), context: harness.projectless_context)

    Then
    harness.wirings.first.first == Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["ue-engine"], group: Dev::RunnerGroupContract.new(name: "ue-hosted")))
    registry.group_writes == [[:select, "d3mlabs", 3, ["d3mlabs/unreal-engine".sum]]]

    Cleanup
    harness.remove!
  end

  test "a --group the org does not have is refused by name before anything enrolls: a human's group is made in the org's settings" do
    Given
    harness = build_harness(scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ue-engine", "--group", "agents"]), context: harness.projectless_context)

    Then
    error = raises Dev::RunnerGroups::NoSuchGroupError
    error.message.include?("no runner group named 'agents'")
    harness.events == []

    Cleanup
    harness.remove!
  end

  test "a custom pool naming no group sits in Default, so Default is what the checkout's repo is admitted to" do
    Given "a Default narrowed to selected repos"
    registry = FakeRegistry.new(groups: { ["d3mlabs", "Default"] => FakeRegistry.group(id: 1, name: "Default") })
    harness = build_harness(registry: registry, scope: "d3mlabs", repo: "d3mlabs/unreal-engine")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ue-engine"]), context: harness.projectless_context)

    Then
    harness.wirings.first.first.group.nil?
    registry.group_writes == [[:select, "d3mlabs", 1, ["d3mlabs/unreal-engine".sum]]]

    Cleanup
    harness.remove!
  end

  test "a human's pool is keyed by its group: a second --labels set into the same group amends the enrolled slot's labels, no second family (dev#1068)" do
    Given "a ue-hosted slot enrolled with labels ue-engine, registered again into ue-hosted with labels gpu alone — nothing in common"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-ue", scope: "d3mlabs", name: "mac1", agent_id: 42, pool: "ue-hosted")
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac1"] => Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: ["ue-engine"], status: "online") },
      groups: { ["d3mlabs", "ue-hosted"] => FakeRegistry.group(id: 3, name: "ue-hosted") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", repo: "d3mlabs/unreal-engine")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "gpu", "--group", "ue-hosted"]), context: harness.projectless_context)

    Then "the slot is amended in place; nothing enrolls beside it, nothing is retired"
    registry.amends == [["d3mlabs", 42, ["gpu"]]]
    harness.enrollments == []
    harness.torn_down == []
    harness.out.string.include?(dir) == false

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "two human pools in two groups are two families: a register into the second leaves the first's slot alone, sharing labels or not (dev#1068)" do
    Given "a ue-hosted slot with labels ue-engine; a register of the same labels into group builders"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ue", scope: "d3mlabs", name: "mac1-ue", agent_id: 42, pool: "ue-hosted")
    registry = FakeRegistry.new(
      runners: { ["d3mlabs", "mac1-ue"] => Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: ["ue-engine"], status: "online") },
      groups: { ["d3mlabs", "builders"] => FakeRegistry.group(id: 9, name: "builders") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs", repo: "d3mlabs/unreal-engine")

    When
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ue-engine", "--group", "builders"]), context: harness.projectless_context)

    Then "a fresh enrollment for the builders family; the ue-hosted slot neither amended nor retired"
    registry.amends == []
    harness.enrollments.length == 1
    harness.wirings.first.first.group == "builders"
    harness.torn_down == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "#{words.join(" ")} is a usage error: #{why}" do
    Given
    harness = build_harness

    When
    context = words.include?("agent") ? harness.agent_context : harness.build_context(name: "Cellbound3D")
    harness.command.call(args: parsed_args(harness.command, words), context: context)

    Then
    error = raises ArgumentError
    error.message.include?(hint)
    harness.wirings == []

    Cleanup
    harness.remove!

    Where
    words                                      | why                                                       | hint
    ["--labels", "x", "--group", "Default"]    | "groups partition an org's runners"                       | "--group goes with --org --labels"
    ["--role", "agent", "--group", "agents"]   | "the agent role names its group"                          | "drop --group agents"
    ["--org"]                                  | "a human's pool has no labels to derive"                  | "registers a grouped role at the org without --org"
  end

  test "--role agent --group ai-flow is the role's own group spelled out, not a contradiction" do
    Given
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) })
    harness = build_harness(registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--group", "ai-flow"]), context: harness.agent_context)

    Then
    harness.wirings.first.first.group == "ai-flow"

    Cleanup
    harness.remove!
  end

  test "a repo-scoped registration under its own label touches no group at all" do
    Given
    registry = FakeRegistry.new
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "Cellbound3D"))

    Then
    registry.group_writes == []
    harness.wirings.first.first.group.nil?

    Cleanup
    harness.remove!
  end

  # --- roles: declare the role, derive the labels and the scope ---

  test "--role agent is the agent role at the org: enrolled there, in the pinned group, no exclusivity question for a repo the group already selects" do
    Given "a checkout whose repo is among the ai-flow group's repos"
    registry = FakeRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => FakeRegistry.group(id: 7, name: "ai-flow", pinned: true) },
      selections: { ["d3mlabs", 7] => [Dev::RunnerRegistry::GroupRepository.new(id: 200, full_name: "d3mlabs/Cellbound-3D")] },
    )
    harness = build_harness(registry: registry, scope: "d3mlabs")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then "the setup was wired at the org; the repo stays in the group"
    0 * harness.ui.confirm
    harness.wirings.first[2] == true
    harness.wirings.first.first.role == AGENT
    registry.group_writes == []
    !harness.out.string.include?("may also use")

    Cleanup
    harness.remove!
  end

  # dev#657: a role is what a project's dev.yml declares — `--role <name>`
  # from the declaring checkout converges the labels and the confinement,
  # and joins the role's group. plans#95: the group is what puts it at the
  # org; dev#1218: what the group pins is its owner's (the fleet's pools
  # file), so register creates no group and pins nothing — the group must
  # be there, and the repo is admitted to it.
  test "--role <grouped> from the declaring checkout enrolls at the org in the role's group as the org has it, with its confinement, pinning nothing" do
    Given "a checkout at 2.3.0 declaring a grouped, confined ue-farm; an org whose ue-farm group the fleet already made"
    farm = Dev::RunnerRole::Declaration.new(
      name: "ue-farm", labels: %w[ue gpu], group: "ue-farm", confinement: Dev::RunnerRole::Confinement::CONFINED,
    )
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ue-farm"] => FakeRegistry.group(id: 4, name: "ue-farm", pinned: true) })
    harness = build_harness(registry: registry, scope: "d3mlabs", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then "the role bound to this repo, its group unpinned (the pins are the group's); the group neither created nor re-converged; the repo admitted; the identity converged; no alias warning"
    config, _repo, org = harness.wirings.fetch(0)
    org == true
    config.role == farm.bind(repo: "d3mlabs/cellbound-3d", version: "2.3.0")
    config.role.group == Dev::RunnerGroupContract.new(name: "ue-farm")
    harness.wirings.last.first.name == "mac1-ue-farm"
    registry.group_writes == [[:select, "d3mlabs", 4, ["d3mlabs/cellbound-3d".sum]]]
    harness.out.string.include?("Admitting d3mlabs/cellbound-3d to group 'ue-farm'")
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("alias") }

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "--role <grouped> from the declaring checkout is refused by name when the org lacks the group: a group is the fleet's to make, not register's" do
    Given
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], group: "ue-farm")
    harness = build_harness(registry: FakeRegistry.new, scope: "d3mlabs", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then
    error = raises Dev::RunnerGroups::NoSuchGroupError
    error.message.include?("no runner group named 'ue-farm'")
    harness.events == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "--role <grouped> --repo a/b enrolls a/b's own lane at the repo with no runner group — a repo has none for config.sh to find — keeping the role's labels and identity" do
    Given "ai-flow's grouped agent role, registered for another repo's own lane (--repo), from the ai-flow checkout"
    agent = Dev::RunnerRole::Declaration.new(
      name: "agent", labels: %w[ai-ask ai-build], group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
    )
    registry = FakeRegistry.new(refused: ["d3mlabs"])
    harness = build_harness(registry: registry, scope: "d3mlabs/cellbound-3d", repo: "d3mlabs/ai-flow", hostname: "mac1")
    root = declaring_checkout(version: "1.0.0")
    context = harness.build_context(name: "ai-flow", root: root, runner_roles: { "agent" => agent })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent", "--repo", "d3mlabs/cellbound-3d"]), context: context)

    Then "repo scope; the config names no group; labels and identity are the role's; nothing written to any group"
    config, _repo, org = harness.wirings.fetch(0)
    org == false
    config.group.nil?
    config.role.group.nil?
    !config.role.org_scoped?
    config.role.labels == %w[ai-ask ai-build]
    config.role.confined?
    registry.group_writes == []
    harness.identities == [["ai-agent", nil, harness.ui, false]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  # dev#700: hosts follow no stream. The job-started hook dev 0.9.x wrote
  # into a slot's dir (dev#658) is removed by register on every slot it
  # touches — the amended ones and the fresh ones — after the slot is
  # enrolled or amended; the one-release migration.
  test "register removes the retired job-started hook from every slot's dir, amended and fresh alike" do
    Given "a checkout at 2.3.0 declaring ue-farm; one slot already enrolled online, --slots 2"
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
    home = Dir.mktmpdir("operator-home-")
    existing = write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs/cellbound-3d", name: "mac1-ue-farm", agent_id: 7)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs/cellbound-3d", "mac1-ue-farm"] => Dev::RunnerRegistry::Runner.new(id: 7, custom_labels: %w[ue gpu], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs/cellbound-3d", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm", "--slots", "2"]), context: context)

    Then "the amended slot's dir and the fresh slot's dir are each cleaned; the migration was built for the host rule's user (none on a Mac)"
    harness.hook_removals == [existing, File.join(home, "actions-runner-ue-farm-2")]
    harness.hook_users == [nil]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([home, root])
  end

  test "the retired hook is removed whatever the role: #{what}" do
    Given "a checkout declaring ue-farm"
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
    harness = build_harness(scope: "d3mlabs/cellbound-3d", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, args), context: context)

    Then "the one slot's dir is cleaned"
    harness.hook_removals == ["/tmp/runner-dir"]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)

    Where
    what              | args
    "a declared role" | ["--role", "ue-farm"]
    "the build host"  | []
  end

  test "on the Linux rule the migration is built to write as the runner user, the enrollments' owner" do
    Given "a Linux host whose runner user is ci"
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "ci", home: runner_home)
    harness = build_harness(runner_user: runner_user, scope: "d3mlabs/cellbound-3d")

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "Cellbound3D"))

    Then
    harness.hook_users == [runner_user]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  # The jobs' gh credential on a host whose enrollments are the operator's
  # own (JobGhToken): the keychain login is unreadable from the runner
  # service, so register gives every slot it touches `GH_TOKEN` in its
  # `.env` — after the slot is enrolled or amended, after the hook is
  # cleaned. On the Linux rule the runner user's own login is the
  # credential, and nothing is asked.
  test "on a Mac register ensures the jobs' gh token on every slot's dir, amended and fresh alike, after the retired hook is cleaned" do
    Given "one slot already enrolled online, --slots 2"
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
    home = Dir.mktmpdir("operator-home-")
    existing = write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs/cellbound-3d", name: "mac1-ue-farm", agent_id: 7)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs/cellbound-3d", "mac1-ue-farm"] => Dev::RunnerRegistry::Runner.new(id: 7, custom_labels: %w[ue gpu], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs/cellbound-3d", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm", "--slots", "2"]), context: context)

    Then "each dir was given the token, once the hook was cleaned; one token object served the family, speaking on the command's Ui"
    fresh = File.join(home, "actions-runner-ue-farm-2")
    harness.token_ensured == [existing, fresh]
    harness.hook_removals == [existing, fresh]
    harness.slot_order.reject { |step, _dir| step == :registration } == [[:hook, existing], [:token, existing], [:hook, fresh], [:token, fresh]]
    harness.token_uis == [harness.ui]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([home, root])
  end

  # dev#959: the register run is the one thing nothing on the host can
  # re-derive — which checkout, under which flags — and the one thing a
  # remedy needs to name. Every slot the run touches records it, after it
  # is enrolled or amended.
  test "register records its registration on every slot's dir, amended and fresh alike: the checkout, the repo, the flags, the role's identity, this dev" do
    Given "one slot already enrolled online, --role ue-farm --slots 2 at the repo, from a declaring checkout"
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], confinement: Dev::RunnerRole::Confinement::CONFINED)
    home = Dir.mktmpdir("operator-home-")
    existing = write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs/cellbound-3d", name: "mac1-ue-farm", agent_id: 7)
    registry = FakeRegistry.new(
      runners: { ["d3mlabs/cellbound-3d", "mac1-ue-farm"] => Dev::RunnerRegistry::Runner.new(id: 7, custom_labels: %w[ue gpu], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs/cellbound-3d", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm", "--slots", "2"]), context: context)

    Then "one writer served the family, built for the enrollments' owner; each dir got the same record — the role's address at this checkout, read from the tree (no ref) at its version, the confined identity — after its hook and token"
    fresh = File.join(home, "actions-runner-ue-farm-2")
    expected = Dev::SlotRegistration.new(
      checkout: root, repo: "d3mlabs/cellbound-3d", org: false, role: "ue-farm", repo_given: false,
      confined_as: "ai-agent", dev_version: Dev::Version.current,
      role_address: Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm"), role_ref: nil, role_version: "2.3.0",
    )
    harness.registrations == [[existing, expected], [fresh, expected]]
    harness.registration_users == [nil]
    harness.slot_order == [[:hook, existing], [:token, existing], [:registration, existing], [:hook, fresh], [:token, fresh], [:registration, fresh]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([home, root])
  end

  test "a build host registered --repo from outside its checkout records the flag, so the remedy repeats it" do
    Given "a Linux host, register --repo with no checkout"
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "ci", home: runner_home)
    harness = build_harness(runner_user: runner_user, scope: "d3mlabs/cellbound-3d", repo_resolver: ->(override) { override || raise("no checkout") })

    When
    harness.command.call(args: parsed_args(harness.command, ["--repo", "d3mlabs/cellbound-3d", "--labels", "cellbound-3d"]), context: harness.projectless_context)

    Then "the record names no checkout and the --repo; the writer writes as the runner user"
    harness.registrations == [["/tmp/runner-dir", Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/cellbound-3d", org: false, role: nil, repo_given: true,
      confined_as: nil, dev_version: Dev::Version.current,
    )]]
    harness.registration_users == ["ci"]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "on the Linux rule no job token is built: the runner user's login is the credential" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "ci", home: runner_home)
    harness = build_harness(runner_user: runner_user, scope: "d3mlabs/cellbound-3d")

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "Cellbound3D"))

    Then
    harness.token_uis == []
    harness.token_ensured == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "a grouped role whose checkout keeps no VERSION enrolls all the same: the role pins nothing, so no series is needed (dev#1218)" do
    Given
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], group: "ue-farm")
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ue-farm"] => FakeRegistry.group(id: 4, name: "ue-farm", pinned: true) })
    harness = build_harness(registry: registry, scope: "d3mlabs")
    root = Dir.mktmpdir("versionless-checkout-")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then
    config, _repo, org = harness.wirings.fetch(0)
    org == true
    config.role == farm.bind(repo: "d3mlabs/cellbound-3d", version: nil)
    config.role.version.nil?

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "--role #{name} outside a project is refused: a role is a dev.yml declaration, or one of dev's builtins with its --labels — #{error}" do
    Given
    harness = build_harness(scope: "d3mlabs", hostname: "mac1")

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", name]), context: harness.projectless_context)

    Then
    e = raises error
    e.message.include?(said)
    harness.wirings == []

    Cleanup
    harness.remove!

    Where
    name           | error                                        | said
    "orchestrator" | Dev::Cli::RoleResolver::UndeclaredRoleError  | "runner role 'orchestrator' is not declared in a dev.yml"
    "reviewer"     | Dev::Cli::RoleResolver::UndeclaredRoleError  | "runner role 'reviewer' is not declared in a dev.yml"
    "agent"        | Dev::Cli::RoleResolver::BuiltinRoleError     | "runner role 'agent' is dev's builtin agent role, declared by no dev.yml — its labels are the pool's: `dev runner register --role agent --labels <labels>`"
  end

  test "--role names a dev.yml role: repo-scoped, its declared labels, named <host>-<role> and placed in actions-runner-<role>" do
    Given "a checkout declaring ue-farm"
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
    harness = build_harness(hostname: "mac1")
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then "a role naming no identity converges none"
    harness.wirings.first.first == Dev::RunnerSetupConfig.new(role: farm.bind(repo: "d3mlabs/cellbound-3d", version: nil))
    harness.wirings.first[2] == false
    harness.wirings.last.first.name == "mac1-ue-farm"
    harness.wirings.last.first.labels == "ue,gpu"
    harness.identities == []

    Cleanup
    harness.remove!
  end

  test "#{words.join(" ")} is refused before anything converges: #{why}" do
    Given
    harness = build_harness
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
    context = harness.build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => farm })

    When
    harness.command.call(args: parsed_args(harness.command, words), context: context)

    Then
    error = raises ArgumentError
    error.message.include?(hint)
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!

    Where
    words                                  | why                                                             | hint
    ["--role", "gpu-farm"]                 | "an undeclared role is the drift path, pointed at dev.yml"      | "runner_roles: { gpu-farm: { labels: [...] } }"
    ["--role", "ue-farm", "--labels", "x"] | "a role's labels are its declaration"                           | "--role ue-farm declares the labels"
    ["--role", "ue-farm", "--org"]         | "an ungrouped role is its repo's; org scope needs a group"      | "drop --org"
  end

  test "--role outside a project is refused: there is no dev.yml to declare it" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: harness.projectless_context)

    Then
    error = raises ArgumentError
    error.message.include?("runner role 'ue-farm' is not declared in a dev.yml")

    Cleanup
    harness.remove!
  end

  # --- the confined identity: one name on every host (plans#95) -------------

  test "a confined role's identity is ai-agent: converged, and written into the slot's record" do
    Given "a checkout declaring ue-farm confined, no slot of it on this host"
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: harness.build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => FARM }))

    Then
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.registrations.map { |_dir, registration| registration.confined_as } == ["ai-agent"]

    Cleanup
    harness.remove!
  end

  test "a re-run over a record naming another user rewrites it: the record is the rule's name, never the host's" do
    Given "a slot of the family enrolled online, its record naming ue-builder (a register that let the host name it); a second slot asked for"
    home = Dir.mktmpdir("operator-home-")
    existing = write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs/cellbound-3d", name: "mac1-ue-farm", agent_id: 7)
    write_registration(existing, confined_as: "ue-builder")
    registry = FakeRegistry.new(
      runners: { ["d3mlabs/cellbound-3d", "mac1-ue-farm"] => Dev::RunnerRegistry::Runner.new(id: 7, custom_labels: %w[ue gpu], status: "online") },
    )
    harness = build_harness(home: home, registry: registry, scope: "d3mlabs/cellbound-3d", hostname: "mac1")
    root = declaring_checkout(version: "2.3.0")
    context = harness.build_context(name: "Cellbound3D", root: root, runner_roles: { "ue-farm" => FARM })

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm", "--slots", "2"]), context: context)

    Then "ai-agent is converged and recorded on both slots"
    harness.identities == [["ai-agent", nil, harness.ui, false]]
    harness.registrations.map { |_dir, registration| registration.confined_as } == %w[ai-agent ai-agent]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([home, root])
  end

  # --- the job identity -------------------------------------------------

  test "where the served repo pins an image, register brings the identity's engine up after the converge, sized from the repo's hint" do
    Given "a container repo (its lock pins an image) with an `engine:` block, declaring a role with a job identity"
    harness = build_harness
    engine = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24)
    root = image_checkout
    context = harness.build_context(name: "Cellbound3D", root: root, engine: engine, runner_roles: { "ue-farm" => FARM })

    When "registering"
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then
    harness.events.first(3) == [[:engine, 8, 24], [:converge], [:engine_up, 8, 24, nil]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "the host step opens the confined identity's frame once, whatever the role registered; the slot is told of it for a confined role alone — #{what}" do
    Given "a Mac (no host rule), a checkout declaring agent and ue-farm, both confined (one identity, ai-agent)"
    harness = build_harness

    When "registering"
    harness.command.call(args: parsed_args(harness.command, words), context: harness.build_context(name: "Cellbound3D", root: harness.ai_flow_checkout, runner_roles: AI_FLOW_ROLES.merge("ue-farm" => FARM)))

    Then "no host rule frame on a Mac; one frame for the one confined identity; the slot is told of it only when its role is confined"
    frames = harness.ui.rows.select { |row| row.fetch(0) == :frame }.map { |row| row.fetch(1) }
    frames.none? { |title| title.start_with?("Host rule") }
    frames.select { |title| title.start_with?("Job identity") } == ["Job identity (ai-agent)"]
    harness.events.count { |event| event == [:converge] } == 1
    harness.events.count { |event| event.first == :after_enroll } == told

    Cleanup
    harness.remove!

    Where
    what                                      | words                  | told
    "the agent declaration"                   | ["--role", "agent"]    | 1
    "the ue-farm declaration"                 | ["--role", "ue-farm"]  | 1
    "a build host: not confined"              | []                     | 0
  end

  test "register brings the engine up for the checked-out repo's hint before converging the job identity (#197)" do
    Given "a container repo with an `engine:` block and an engine provisioner that records its call"
    harness = build_harness
    resources = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24)
    root = image_checkout
    context = harness.build_context(name: "Cellbound3D", root: root, engine: resources, runner_roles: { "ue-farm" => FARM })

    When "registering"
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: context)

    Then "the engine step is register's first act — same entry as `dev up`'s — then the identity"
    harness.events.first(3) == [[:engine, 8, 24], [:converge], [:engine_up, 8, 24, nil]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "register without a project (--org) has no hint and leaves the engine alone" do
    Given "an org registration from outside any checkout"
    harness = build_harness

    When "registering"
    harness.command.call(args: parsed_args(harness.command, ["--org", "--labels", "ai-build"]), context: harness.projectless_context)

    Then
    harness.events.none? { |event| event.first == :engine }

    Cleanup
    harness.remove!
  end

  test "a project whose lock pins no image registers without touching the engine" do
    Given "a plain repo"
    harness = build_harness

    When "registering"
    harness.command.call(args: no_args, context: harness.build_context(name: "Plain"))

    Then
    harness.events.none? { |event| event.first == :engine }

    Cleanup
    harness.remove!
  end

  test "the confined identity reaches the identity factory with the context's Ui; without a host rule (a Mac) no runner user does" do
    Given "a checkout declaring ue-farm confined"
    harness = build_harness

    When "registering the role"
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: harness.build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => FARM }))

    Then "ai-agent, no runner user, the Ui for the identity to speak on"
    harness.identities == [["ai-agent", nil, harness.ui, false]]

    Cleanup
    harness.remove!
  end

  # plans#59: on Linux the sudoers edge is runner → job identity, so the
  # identity learns who the runner user is from the host rule register
  # converged.
  test "under the host rule, the runner user's name reaches the identity factory" do
    Given "a Linux host (a runner user)"
    runner_home = Dir.mktmpdir("runner-home-")
    harness = build_harness(runner_user: fake_runner_user(name: "runner", home: runner_home))

    When "registering"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    harness.identities == [["ai-agent", "runner", harness.ui, false]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  # plans#61: the container fact reaches the identity factory, so on Linux
  # an image-built repo's identity is the in-container adapter — no user,
  # no edge — and its engine step runs after the converge as on any host.
  test "where the served repo pins an image, the identity factory is told so — #{what}" do
    Given "a container repo (its lock pins an image) referencing the agent role, on #{what}"
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = host_rule.call(runner_home)
    # The runner user's reach over the lock (the Linux rule's check) is another test's.
    reach = typed_mock(Dev::HostReach)
    harness = build_harness(runner_user: runner_user, reach: reach, pins: [AI_FLOW_PIN], role_address_loader: FakeRoleAddressLoader.new(AGENT_AT_V2 => ADDRESSED_AGENT_AT_V2))
    root = image_checkout
    context = harness.build_context(name: "snappy", root: root, runner_roles: { "agent" => AGENT_REFERENCE })

    When "registering the lane"
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: context)

    Then "the identity is asked for with the container fact; the engine, the converge, then the identity's engine step"
    _ * reach.check!([AI_FLOW_PIN])
    harness.identities == [["ai-agent", runner_user&.name, harness.ui, true]]
    harness.events.first(3) == [[:engine, nil, nil], [:converge], [:engine_up, nil, nil, nil]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([runner_home, root])

    Where
    what               | host_rule
    "the Linux rule"   | ->(home) { FakeRunnerUser.new(name: "runner", home: home) }
    "a Mac"            | ->(_home) {}
  end

  # --- the host rule: a runner user on Linux (dev#310) -----------------

  test "on Linux, register converges the shared data root and the runner user, checks its gh login, then enrolls as it" do
    Given "a Linux host (the factory answers a runner user) and a fresh scope"
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    provisioner = typed_mock(Dev::LinuxDataRootProvisioner)
    harness = build_harness(runner_user: runner_user, data_root_provisioner: provisioner)
    sequence = sequence("host rule")
    # call order: the runner user joins the data root's group and the login runs as that user, so root, then user, then login is the contract
    provisioner.expects(:provision!).once.with(ui: harness.ui).in_sequence(sequence)
    runner_user.expects(:converge!).once.in_sequence(sequence)
    # The login gate asks at the terminal through the runner user's own Ui (the factory handed it the context's).
    runner_user.expects(:ensure_gh_authenticated!).once.with.in_sequence(sequence)

    When "registering a confined role in the checkout"
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: harness.build_context(name: "cellbound3d", runner_roles: { "ue-farm" => FARM }))

    Then "the runner user's work precedes the job identity and the enrollment; the setup is wired for the runner user; the user speaks on the context's Ui"
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]
    harness.wirings.fetch(0).fetch(3) == runner_user
    harness.factory_uis == [harness.ui]
    # The runner user's work is framed as the host rule, the identity's as the job identity — in that order, before the enrollment's.
    harness.ui.rows.select { |row| row.fetch(0) == :frame }.first(2) == [[:frame, "Host rule (runner)", 0], [:frame, "Job identity (ai-agent)", 0]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "with a checkout, register checks the runner user's reach over the lock after the gh login and before any contract: unreachable refuses with the grants" do
    Given "a runner user that cannot read one of the repo's gh pins"
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    reach = typed_mock(Dev::HostReach)
    pins = [Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "1", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })]
    harness = build_harness(runner_user: runner_user, reach: reach, pins: pins)

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "cellbound3d"))

    Then "the lock was read from the checkout; nothing converged or enrolled"
    1 * reach.check!(pins) >> raises(Dev::HostReach::UnreachableError, "runner cannot read d3mlabs/unreal-engine")
    error = raises Dev::HostReach::UnreachableError
    error.message.include?("d3mlabs/unreal-engine")
    harness.reach_roots == [Pathname.new("/tmp/runner-test")]
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "reach is not checked without a checkout (--org, a human's pool) or without a runner user (a Mac)" do
    Given
    reach = typed_mock(Dev::HostReach)
    registry = FakeRegistry.new(groups: { ["d3mlabs", "ue-hosted"] => FakeRegistry.group(id: 5, name: "ue-hosted") })
    runner_home = Dir.mktmpdir("runner-home-")
    org = build_harness(registry: registry, scope: "d3mlabs", runner_user: fake_runner_user(name: "runner", home: runner_home), reach: reach)
    mac = build_harness(runner_user: nil, reach: reach)

    When
    org.command.call(args: parsed_args(org.command, ["--org", "--labels", "ue-engine", "--group", "ue-hosted"]), context: org.projectless_context)
    mac.command.call(args: no_args, context: mac.build_context(name: "cellbound3d"))

    Then
    0 * reach.check!
    org.reach_roots == []
    mac.reach_roots == []

    Cleanup
    org.remove!
    mac.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "the runner user the host rule resolves (a host handed to ci) is the one the enrollment is wired for" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "ci", home: runner_home)
    harness = build_harness(runner_user: runner_user)

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "cellbound3d"))

    Then
    harness.wirings.fetch(0).fetch(3) == runner_user
    harness.ui.rows.select { |row| row.fetch(0) == :frame }.first == [:frame, "Host rule (ci)", 0]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "a runner user with no gh login stops register before any contract or enrollment: the error carries the login command" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    harness = build_harness(runner_user: runner_user)

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "cellbound3d"))

    Then
    _ * runner_user.ensure_gh_authenticated! >> raises(Dev::RunnerUser::GhLoginRequiredError, "sudo -iu runner gh auth login --with-token")
    error = raises Dev::RunnerUser::GhLoginRequiredError
    error.message.include?("gh auth login --with-token")
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "an enrollment owned by another user — the operator's own, from before the rule — is drift: register says whose it is, asks, tears it down and enrolls fresh as the runner user" do
    Given "an online enrollment in the operator's home, and a runner user as the rule (named so it cannot be this test's own user: hosted CI runs as `runner`)"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    registry = FakeRegistry.new(
      runners: { ["JPDuchesne/snappy", "JPSFF"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "online") },
    )
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "svc-runner", home: runner_home)
    harness = build_harness(home: home, registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy", runner_user: runner_user)

    When "registering in the snappy checkout"
    harness.command.call(args: no_args, context: harness.build_context(name: "snappy"))

    Then "torn down (as its owner — the teardown's business), then the fresh ceremony as the runner user; nothing amended"
    1 * harness.ui.confirm("Unregister these and enroll fresh?") >> true
    harness.torn_down.map(&:dir) == [dir]
    harness.events == [[:run]]
    harness.wirings.fetch(0).fetch(3) == runner_user
    registry.amends == []
    harness.out.string.include?("runs as #{Etc.getpwuid(Process.uid).name}, not svc-runner")
    harness.out.string.include?("~/actions-runner-snappy (no service)")

    Cleanup
    harness.remove!
    FileUtils.rm_rf([home, runner_home])
  end

  test "an enrollment under the runner user's home, owned by it and online, is the steady state: the amend path, no question" do
    Given "the enrollment where the rule puts it (owned by this test's user, who plays the runner user)"
    runner_home = Dir.mktmpdir("runner-home-")
    write_runner(runner_home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 9)
    registry = FakeRegistry.new(
      runners: { ["JPDuchesne/snappy", "JPSFF"] => Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "online") },
    )
    runner_user = fake_runner_user(name: Etc.getpwuid(Process.uid).name, home: runner_home)
    harness = build_harness(registry: registry, scope: "JPDuchesne/snappy", repo: "JPDuchesne/snappy", runner_user: runner_user)

    When "registering"
    harness.command.call(args: no_args, context: harness.build_context(name: "snappy"))

    Then
    0 * harness.ui.confirm
    harness.torn_down == []
    harness.events == []
    harness.out.string.include?("nothing to amend")

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "on a Mac there is no runner user: no data root step, the setup wired for the invoking user" do
    Given "the factory answers nil, as RunnerUser.for_host does off Linux"
    provisioner = typed_mock(Dev::LinuxDataRootProvisioner)
    harness = build_harness(runner_user: nil, data_root_provisioner: provisioner)

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "cellbound3d"))

    Then
    0 * provisioner.provision!
    harness.wirings.fetch(0).fetch(3).nil?

    Cleanup
    harness.remove!
  end

  # --- the WSL runner host (dev#261) ------------------------------------

  test "in a WSL2 distro, register converges the WSL runner host with the checkout's engine hint, after the runner user and before the job identity" do
    Given "a Linux host in WSL: a runner user and a WSL runner host, and a checkout with an engine hint declaring a role with an identity"
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    wsl_runner_host = typed_mock(Dev::WslRunnerHost)
    hint = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24)
    harness = build_harness(runner_user: runner_user, wsl_runner_host: wsl_runner_host)
    sequence = sequence("wsl runner host")
    # call order: the Windows side is converged after the runner user's login, so the restart it may ask for finds a host already under the rule
    runner_user.expects(:ensure_gh_authenticated!).once.in_sequence(sequence)
    wsl_runner_host.expects(:converge!).once.with(resources: hint).in_sequence(sequence)

    When "registering in the checkout"
    harness.command.call(args: parsed_args(harness.command, ["--role", "ue-farm"]), context: harness.build_context(name: "cellbound3d", engine: hint, runner_roles: { "ue-farm" => FARM }))

    Then "the identity and the enrollment came after"
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "the WSL runner host refusing (no interop, a restart due) stops register before any identity or enrollment" do
    Given
    wsl_runner_host = typed_mock(Dev::WslRunnerHost)
    harness = build_harness(wsl_runner_host: wsl_runner_host)

    When
    harness.command.call(args: no_args, context: harness.build_context(name: "cellbound3d"))

    Then
    _ * wsl_runner_host.converge! >> raises(Dev::WslRunnerHost::RestartRequiredError, "wsl --shutdown, then `dev runner up` again")
    error = raises Dev::WslRunnerHost::RestartRequiredError
    error.message.include?("wsl --shutdown")
    harness.events == []
    harness.wirings == []

    Cleanup
    harness.remove!
  end

  test "off WSL (a Mac, a bare Linux box) there is no WSL runner host step: --org without a checkout converges nothing Windows-side" do
    Given "the default harness: the WSL runner host is nil, as WslRunnerHost.for_host answers off WSL"
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "agent"]), context: harness.agent_context)

    Then
    harness.events == [[:converge], [:run], [:after_enroll, "/tmp/runner-dir", 1]]

    Cleanup
    harness.remove!
  end

  test "register's usage carries the three-identity table and the runner-user rule: who mints, who owns, who installs; the login line; examples" do
    Given "the full desc, as `dev runner register --help` prints it"
    desc = usage_command.desc

    Expect "a one-line summary first, then the detail"
    desc.lines.fetch(0).chomp == "Enroll this host as a self-hosted runner in a role, converging its contracts"
    desc.include?("Runner names are <hostname>-<role>[-n]")
    desc.include?("runner_roles:")
    desc.include?("mints the registration token")
    desc.include?("owns the enrollment")
    desc.include?("installs the service unit")
    desc.include?("runner user")
    desc.include?("register's first step is `dev runner up`")
    desc.include?("the Linux runner user (`runner` here)")
    !desc.include?("--as")
    desc.include?("dev runner register --role d3mlabs/ai-flow:agent --slots 3")
    desc.include?("Scope is the declaration's, not the directory's")
    desc.include?("dev runner register --org --labels ue-engine --group ue-hosted")
    desc.include?("GITHUB_TOKEN")
  end

  # dev#613: the usage's by-hand commands are the ones to type on *this*
  # host — the runner user as the host resolves it (the prefix's owner
  # after a hand-over), not the rule's default; the default stands in off
  # Linux, where the text describes the Linux rule.
  test "register's usage spells its by-hand commands with the runner user this host resolves — #{what}" do
    Given "a command whose host rule answers #{what}, asked for its usage"
    factory_uis = []
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(
      runner_user_factory: ->(user_ui) {
        factory_uis << user_ui
        runner_user
      },
    )

    When
    desc = command.desc

    Then "every by-hand command carries the name; the rule's default is still named as the rule; the user was named on the usage's own sink"
    factory_uis.map(&:class) == [Dev::NoUi]
    desc.include?("the Linux runner user (`#{spelled}` here)")
    desc.include?("`dev runner up --help`'s to tell")

    Where
    what                     | runner_user | spelled
    "a host handed to ci"    | ci_identity | "ci"
    "no runner user (a Mac)" | nil         | "runner"
  end

  test "the default host rule is RunnerUser.for_host, asked for this host's runner user when the usage is spelled" do
    Given "register with every default, the host rule intercepted at its platform seam"
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new

    When
    desc = command.desc

    Then "no runner user resolved (a Mac): the rule's default stands in"
    1 * Dev::RunnerUser.for_host(ui: instance_of(Dev::NoUi)) >> nil
    desc.include?("the Linux runner user (`runner` here)")
  end

  # --- plumbing ---------------------------------------------------------

  test "the default factories build the real collaborators" do
    Given "a command with its default wiring, every construction boundary intercepted"
    # RunnerSetup#run registers the host, so the test intercepts the
    # construction boundary and asserts the default factories' wiring (the
    # bare ue-engine label is a build host: no job identity to converge).
    # Discovery is redirected at an empty home so the run never
    # depends on this machine's enrollments, and the host rule is answered
    # at its platform seam so the run never converges a user on this one.
    empty_home = Dir.mktmpdir("empty-home-")
    records_dir = Dir.mktmpdir("host-records-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    context = projectless_context
    # The two gh seams the default wiring reaches before anything converges:
    # the checkout's repo, and the operator pre-flight's probe of its runners.
    registry = typed_mock(Dev::RunnerRegistry)
    setup = typed_mock(Dev::RunnerSetup)
    # The WSL runner host is answered at its platform seam too, so the run never converges Windows-side on a WSL host.
    # No runner user: the jobs' credential is JobGhToken's, stubbed at its seam here (its own default is tested below).

    When "a command with default wiring runs register"
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(host_records: no_host_records(records_dir), runner_host_factory: platform_free_runner_host(records_dir), job_token_factory: ->(_ui) { no_op_job_token }, registration_writer_factory: ->(_user) { no_op_registration_writer })
    command.call(args: parsed_args(command, ["--labels", "ue-engine"]), context: context)

    Then "the expectations on the construction boundary hold: the host rule is asked over the context's Ui"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: context.ui) >> nil
    1 * Dev::RunnerSetup.current_repo >> "owner/repo"
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["ue-engine"])), repo: "owner/repo", org: false, as_user: nil, home: nil, path: nil, host_name: nil, ui: context.ui) >> setup
    _ * registry.repository >> Dev::RunnerRegistry::Repository.new(id: 1, full_name: "owner/repo", visibility: "private")
    1 * registry.find(scope: "owner/repo", name: "") >> nil
    # The rule's lookup (dev#565): the fresh slot's name, held by nobody.
    1 * registry.find(scope: "owner/repo", name: "box") >> nil
    1 * setup.run
    _ * setup.resolve_dir >> "/tmp/runner-dir"
    _ * setup.resolve_name >> "box"
    _ * setup.resolve_scope >> "owner/repo"

    Cleanup
    FileUtils.rm_rf([empty_home, records_dir])
  end

  # dev#1208: a host a fleet named is named so by every verb — register's
  # slots included, through the setup's `host_name:`.
  test "the default setup factory names the slots from the host's fleet record when it keeps one" do
    Given "a host that joined d3mlabs/fleet as jpd-mbp, and a bare register with default wiring"
    empty_home = Dir.mktmpdir("empty-home-")
    records_dir = Dir.mktmpdir("host-records-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    context = projectless_context
    registry = typed_mock(Dev::RunnerRegistry)
    setup = typed_mock(Dev::RunnerSetup)
    records = no_host_records(records_dir)
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 7, joined_at: Time.utc(2026, 12, 28)))

    When
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(host_records: records, runner_host_factory: platform_free_runner_host(records_dir), job_token_factory: ->(_ui) { no_op_job_token }, registration_writer_factory: ->(_user) { no_op_registration_writer })
    command.call(args: parsed_args(command, ["--labels", "ue-engine"]), context: context)

    Then "the setup is built with the record's name, and the slot is looked up under it"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: context.ui) >> nil
    1 * Dev::RunnerSetup.current_repo >> "owner/repo"
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["ue-engine"])), repo: "owner/repo", org: false, as_user: nil, home: nil, path: nil, host_name: "jpd-mbp", ui: context.ui) >> setup
    _ * registry.repository >> Dev::RunnerRegistry::Repository.new(id: 1, full_name: "owner/repo", visibility: "private")
    1 * registry.find(scope: "owner/repo", name: "") >> nil
    1 * registry.find(scope: "owner/repo", name: "jpd-mbp") >> nil
    1 * setup.run
    _ * setup.resolve_dir >> "/tmp/runner-dir"
    _ * setup.resolve_name >> "jpd-mbp"
    _ * setup.resolve_scope >> "owner/repo"

    Cleanup
    FileUtils.rm_rf([empty_home, records_dir])
  end

  test "the default host convergence is `dev runner up`'s RunnerHost, built over the Ui, register's host rule and its discovery" do
    Given "a bare register with default wiring, RunnerHost intercepted where the default factory builds it (its own defaults probe the platform), gh answered at its seams"
    empty_home = Dir.mktmpdir("empty-home-")
    records_dir = Dir.mktmpdir("host-records-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    host = typed_mock(Dev::RunnerHost)
    registry = typed_mock(Dev::RunnerRegistry)
    setup = typed_mock(Dev::RunnerSetup)
    context = projectless_context

    When "a command with default wiring runs register"
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(host_records: no_host_records(records_dir), job_token_factory: ->(_ui) { no_op_job_token }, registration_writer_factory: ->(_user) { no_op_registration_writer })
    command.call(args: parsed_args(command, ["--labels", "ue-engine"]), context: context)

    Then "the host was built once, over the Ui and the discovery register reads enrollments from, and converged with no checkout and no identity"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerHost.new(ui: context.ui, runner_user_factory: instance_of(Proc), discovery: empty_discovery) >> host
    1 * host.converge!(checkout: nil, job_identities: []) >> Dev::RunnerHost::Converged.new(runner_user: nil, identities: {})
    1 * Dev::RunnerSetup.current_repo >> "owner/repo"
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["ue-engine"])), repo: "owner/repo", org: false, as_user: nil, home: nil, path: nil, host_name: nil, ui: context.ui) >> setup
    _ * registry.repository >> Dev::RunnerRegistry::Repository.new(id: 1, full_name: "owner/repo", visibility: "private")
    1 * registry.find(scope: "owner/repo", name: "") >> nil
    1 * registry.find(scope: "owner/repo", name: "box") >> nil
    1 * setup.run
    _ * setup.resolve_dir >> "/tmp/runner-dir"
    _ * setup.resolve_name >> "box"
    _ * setup.resolve_scope >> "owner/repo"

    Cleanup
    FileUtils.rm_rf([empty_home, records_dir])
  end

  test "the default lock reader is the checkout's deps.lock: a referenced role is read at the series tag of the version pinned there" do
    Given "a checkout whose lock pins ai-flow at 2.0.0 and references agent from it; a default-wired register over a gh that records each query and answers 404"
    root = Dir.mktmpdir("locked-checkout-")
    File.write(File.join(root, "deps.lock"), "gh:\n  ai-flow:\n    group: build\n    version: 2.0.0\n    repo: d3mlabs/ai-flow\n")
    queries = []
    gh = Class.new(Dev::RunnerSetup::Executor) do
      define_method(:capture) do |*argv, chdir: nil, stdin: nil, env: {}|
        queries << argv
        ["", "gh: Not Found (HTTP 404)", false]
      end
    end.new
    loader = Dev::Cli::RoleAddressLoader.new(executor: gh, parser: Dev::Cli::RunnerRoleParser.new)
    context = build_context(name: "Cellbound3D", root: root, runner_roles: { "agent" => AGENT_REFERENCE })

    When
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(role_resolver: Dev::Cli::RoleResolver.new(loader: loader))
    command.call(args: parsed_args(command, ["--role", "agent"]), context: context)

    Then "the declaring repo was asked at the series tag of the version the lock on disk pins (its VERSION, then its dev.yml), and the answer's refusal is the verb's"
    error = raises Dev::Cli::RoleAddressLoader::QueryError
    error.message.include?("at v2")
    queries.length == 2
    queries.all? { |query| query.include?("ref=v2") }
    queries.first.last == "repos/d3mlabs/ai-flow/contents/VERSION"
    queries.last.last == "repos/d3mlabs/ai-flow/contents/dev.yml"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "register's first step is the host convergence: the checkout's lock is checked as the runner user, who then owns the enrollment" do
    Given "a checkout with one gh pin in its lock, a runner user as the host rule, and HostReach intercepted at construction"
    root = Dir.mktmpdir("locked-checkout-")
    File.write(File.join(root, "deps.lock"), "gh:\n  UnrealEngine:\n    group: build\n    version: 5.6.1-css-83\n    repo: satisfactorymodding/UnrealEngine\n")
    empty_home = Dir.mktmpdir("empty-home-")
    records_dir = Dir.mktmpdir("host-records-")
    runner_home = Dir.mktmpdir("runner-home-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    runner_user = fake_runner_user(name: "svc-runner", home: runner_home)
    context = build_context(name: "snappy", root: root)
    reach = typed_mock(Dev::HostReach)
    the_lock = Dev::Deps::LockfileStore.new(dir: Pathname(root)).read.pins
    registry = typed_mock(Dev::RunnerRegistry)
    setup = typed_mock(Dev::RunnerSetup)

    When "registering in that checkout with default wiring"
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(host_records: no_host_records(records_dir), runner_host_factory: platform_free_runner_host(records_dir), registration_writer_factory: ->(_user) { no_op_registration_writer })
    command.call(args: parsed_args(command, ["--labels", "ue-engine"]), context: context)

    Then "the lock was read from the checkout and checked as the runner user"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: context.ui) >> runner_user
    1 * Dev::HostReach.new(identity: runner_user) >> reach
    1 * Dev::RunnerSetup.current_repo >> "owner/repo"
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["ue-engine"])), repo: "owner/repo", org: false, as_user: "svc-runner", home: runner_user.home, path: "/opt/brew/bin:/usr/bin", host_name: nil, ui: context.ui) >> setup
    the_lock.map(&:name) == ["UnrealEngine"]
    1 * reach.check!(the_lock)
    _ * registry.repository >> Dev::RunnerRegistry::Repository.new(id: 1, full_name: "owner/repo", visibility: "private")
    1 * registry.find(scope: "owner/repo", name: "") >> nil
    1 * registry.find(scope: "owner/repo", name: "box") >> nil
    1 * setup.run
    _ * setup.resolve_dir >> "/tmp/runner-dir"
    _ * setup.resolve_name >> "box"
    _ * setup.resolve_scope >> "owner/repo"

    Cleanup
    FileUtils.rm_rf([root, empty_home, records_dir, runner_home])
  end

  test "the default repo resolver asks RunnerSetup.current_repo — the one gh seam" do
    Given "a bare register with default wiring, gh answered at RunnerSetup's seam"
    empty_home = Dir.mktmpdir("empty-home-")
    records_dir = Dir.mktmpdir("host-records-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    registry = typed_mock(Dev::RunnerRegistry)
    setup = typed_mock(Dev::RunnerSetup)
    context = build_context(name: "Cellbound3D")

    When "running bare register inside a checkout whose dev.yml name differs"
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(host_records: no_host_records(records_dir), runner_host_factory: platform_free_runner_host(records_dir, runner_user: nil), job_token_factory: ->(_ui) { no_op_job_token }, registration_writer_factory: ->(_user) { no_op_registration_writer })
    command.call(args: no_args, context: context)

    Then "the label came from gh's repo name, lowercased"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerSetup.current_repo >> "d3mlabs/Cellbound-3D"
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.build_host(labels: ["cellbound-3d"])), repo: "d3mlabs/Cellbound-3D", org: false, as_user: nil, home: nil, path: nil, host_name: nil, ui: context.ui) >> setup
    _ * registry.repository >> Dev::RunnerRegistry::Repository.new(id: 1, full_name: "d3mlabs/Cellbound-3D", visibility: "private")
    1 * registry.find(scope: "d3mlabs/Cellbound-3D", name: "") >> nil
    1 * registry.find(scope: "d3mlabs/Cellbound-3D", name: "box") >> nil
    1 * setup.run
    _ * setup.resolve_dir >> "/tmp/runner-dir"
    _ * setup.resolve_name >> "box"
    _ * setup.resolve_scope >> "d3mlabs/Cellbound-3D"

    Cleanup
    FileUtils.rm_rf([empty_home, records_dir])
  end

  test "the identity the host convergence built (JobIdentity.for_host over the role's user, the runner user and the Ui) is the one told of the slot" do
    Given "a checkout declaring a confined role, register with default wiring, JobIdentity intercepted at its platform seam"
    empty_home = Dir.mktmpdir("empty-home-")
    records_dir = Dir.mktmpdir("host-records-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    context = build_context(name: "Cellbound3D", runner_roles: { "ue-farm" => FARM })
    # A Mac: no runner user, so the identity is spawned from the operator (nil).
    identity = typed_mock(Dev::JobIdentity)
    # The jobs' credential, the default wiring's other Mac-side construction (JobGhToken).
    token = typed_mock(Dev::JobGhToken)
    # The registration record's writer (SlotRegistration::Writer), built for the enrollments' owner — the operator here.
    writer = typed_mock(Dev::SlotRegistration::Writer)
    registry = typed_mock(Dev::RunnerRegistry)
    setup = typed_mock(Dev::RunnerSetup)
    role = FARM.bind(repo: "owner/repo", version: nil)

    When "registering the declared role in that checkout with default wiring"
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(host_records: no_host_records(records_dir), runner_host_factory: platform_free_runner_host(records_dir))
    command.call(args: parsed_args(command, ["--role", "ue-farm"]), context: context)

    Then "the identity for_host built was the one converged and told of the slot"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: context.ui) >> nil
    1 * Dev::RunnerSetup.current_repo >> "owner/repo"
    1 * Dev::JobIdentity.for_host(user: "ai-agent", runner_user: nil, ui: context.ui, containerized: false) >> identity
    1 * Dev::JobGhToken.new(ui: context.ui) >> token
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: role), repo: "owner/repo", org: false, as_user: nil, home: nil, path: nil, host_name: nil, ui: context.ui) >> setup
    1 * Dev::RunnerSetup.new(config: Dev::RunnerSetupConfig.new(role: role, dir: "/tmp/runner-dir", name: "box-ue-farm", replace: false), repo: "owner/repo", org: false, as_user: nil, home: nil, path: nil, host_name: nil, ui: context.ui) >> setup
    1 * identity.converge!
    1 * identity.after_enroll!(runner_dir: "/tmp/runner-dir", slot: 1)
    1 * token.ensure!(runner_dir: "/tmp/runner-dir")
    1 * Dev::SlotRegistration::Writer.new(as_user: nil) >> writer
    1 * writer.write!(Dev::SlotRegistration.new(checkout: "/tmp/runner-test", repo: "owner/repo", org: false, role: "ue-farm", repo_given: false, confined_as: "ai-agent", dev_version: Dev::Version.current, role_address: Dev::RunnerRole::Address.parse("owner/repo:ue-farm")), runner_dir: "/tmp/runner-dir")
    _ * registry.repository >> Dev::RunnerRegistry::Repository.new(id: 1, full_name: "owner/repo", visibility: "private")
    1 * registry.find(scope: "owner/repo", name: "") >> nil
    1 * registry.find(scope: "owner/repo", name: "box-ue-farm") >> nil
    1 * setup.run
    _ * setup.resolve_dir >> "/tmp/runner-dir"
    # The host; a declared role's slot 1 is named apart from it
    # (`<host>-<role>`), so the enrolling setup is a second construction
    # told its name and dir.
    _ * setup.resolve_name >> "box"
    _ * setup.resolve_scope >> "owner/repo"

    Cleanup
    FileUtils.rm_rf([empty_home, records_dir])
  end

  private

  # The dirs the harness makes for itself (the home discovery scans, the
  # fleet records' dir, the ai-flow checkout) live under `scratch`, gone
  # with `remove!`.
  Harness = Struct.new(:command, :wirings, :events, :out, :torn_down, :ui, :factory_uis, :reach_roots, :identities,
    :hook_removals, :hook_users, :token_ensured, :token_uis, :slot_order, :references, :registrations, :registration_users,
    :scratch, keyword_init: true) do
    # A project context carrying this harness's Ui — the terminal the
    # command asks at — and the runner roles its dev.yml declares.
    def build_context(name:, engine: nil, root: "/tmp/runner-test", runner_roles: {})
      Dev::Cli::ExecutionContext.new(
        ui: ui,
        project: Dev::Cli::ProjectContext.new(name: name, root: Pathname.new(root), engine: engine, runner_roles: runner_roles),
      )
    end

    # The same, with no project (`--org`).
    def projectless_context
      Dev::Cli::ExecutionContext.new(ui: ui)
    end

    # The ai-flow checkout: a project declaring agent and orchestrator
    # (AI_FLOW_ROLES) at AI_FLOW_VERSION — what `--role agent` is registered from.
    def agent_context(name: "Cellbound3D")
      build_context(name: name, root: ai_flow_checkout, runner_roles: AI_FLOW_ROLES)
    end

    # The ai-flow checkout's root, under the scratch dir: its VERSION reads AI_FLOW_VERSION.
    def ai_flow_checkout
      @ai_flow_checkout ||= Dir.mktmpdir("ai-flow-checkout-", scratch).tap do |root|
        File.write(File.join(root, Dev::Lifecycle::ProjectVersion::FILE_NAME), "#{AI_FLOW_VERSION}\n")
      end
    end

    # Remove every dir the harness made.
    def remove!
      FileUtils.rm_rf(scratch)
    end

    # The enrollments run (`config.sh` ceremonies), apart from the job
    # identity's own events — for tests about which slots enroll.
    def enrollments
      events.select { |event| event == [:run] }
    end
  end

  # A command over recording seams: the setup factory records each
  # (config, repo, org) wiring — the repo as register derived it — and
  # answers with a setup recording its run;
  # the engine step records its provision in `events`; the identity
  # factory records who it was asked for (user, runner user, Ui) and
  # answers a job identity recording its lifecycle in `events`;
  # discovery reads a real (tmp) home — the harness's own under its
  # scratch dir unless the test hands one in; the registry is the injected
  # fake; the teardown resolves for real over that home but only records
  # what it would remove; the Ui is a RecordingUi over the same `out`
  # (plain tier, so `out.string` reads every line) each test scripts (tests
  # that say nothing tolerate no question).
  def build_harness(home: nil, registry: FakeRegistry.new,
                    scope: "d3mlabs/cellbound-3d", repo: "d3mlabs/cellbound-3d",
                    repo_resolver: nil, runner_user: nil, data_root_provisioner: nil, wsl_runner_host: nil, reach: nil,
                    pins: [], hostname: "mac1", refresher: ->(_scope) { raise "no refresh expected" },
                    role_address_loader: FakeRoleAddressLoader.new({}))
    scratch = Dir.mktmpdir("runner-register-harness-")
    home ||= Dir.mktmpdir("operator-home-", scratch)
    wirings = []
    events = []
    torn_down = []
    factory_uis = []
    reach_roots = []
    identities = []
    hook_removals = []
    hook_users = []
    token_ensured = []
    token_uis = []
    registrations = []
    registration_users = []
    # The per-slot steps in the order they ran, hook, token and registration interleaved.
    slot_order = []
    out = StringIO.new
    # A setup per dir: the default one for a config naming none, one
    # resolving to the config's dir otherwise (a further slot's, or a
    # re-enrollment's).
    setups = Hash.new do |cache, dir|
      cache[dir] = RecordingSetup.new(dir: dir || "/tmp/runner-dir", hostname: hostname, scope: scope, events: events)
    end
    discovery = Dev::RunnerDiscovery.new(home: home)
    teardown = Dev::RunnerTeardown.new(executor: nil)
    teardown.define_singleton_method(:teardown!) { |enrollment, ui:| torn_down << enrollment }
    ui = RecordingUi.new(out: out)
    # The host rule's seam: nil is a Mac (no runner user); a test on the
    # Linux rule injects one and sees which Ui the user was handed to
    # speak on.
    runner_user_factory = ->(user_ui) {
      factory_uis << user_ui
      runner_user
    }
    # The lock as the reach check and a referenced role read it.
    pins_reader = ->(root) {
      reach_roots << root
      pins
    }
    command = Dev::Cli::Builtins::RunnerRegisterCommand.new(
      runner_setup_factory: ->(config, repo, org, as_user, ui) {
        wirings << [config, repo, org, as_user, ui]
        setups[config.dir]
      },
      runner_user_factory: runner_user_factory,
      # `dev runner up`'s implementation, register's first step, over the
      # same recording seams: the data root step, the WSL runner host
      # (dev#261: nil is any host but a WSL2 distro), the reach check, the
      # job identity factory (who it is, the runner user it is spawned
      # from, the Ui it speaks on), the engine step; no agent provider
      # configured.
      runner_host_factory: ->(host_ui) {
        Dev::RunnerHost.new(
          ui: host_ui,
          runner_user_factory: runner_user_factory,
          agent_provider: -> {},
          identity_factory: ->(user, runner_user_name, identity_ui, container) {
            identities << [user, runner_user_name, identity_ui, container]
            recorded_identity(events)
          },
          engine_provisioner: RecordingEngineProvisioner.new(events: events),
          data_root_provisioner: data_root_provisioner,
          wsl_runner_host: wsl_runner_host,
          discovery: discovery,
          pins_reader: pins_reader,
          reach_factory: ->(_identity) { reach || Dev::HostReach.new(identity: runner_user, executor: nil) },
          host_records: no_host_records(scratch),
        )
      },
      pins_reader: pins_reader,
      # What `gh repo view` would answer for the enclosing checkout, unless overridden.
      repo_resolver: repo_resolver || ->(override) { override || repo },
      discovery: discovery,
      registry: registry,
      teardown: teardown,
      refresher: refresher,
      # The retired job-started hook's migration (dev#700): which slot dirs
      # it was asked to clean, and the runner user it was built to write as.
      retired_hook_factory: ->(hook_user, _ui) {
        hook_users << hook_user
        RecordingRetiredJobHook.new(removals: hook_removals, slot_order: slot_order)
      },
      # The jobs' gh credential (JobGhToken): built once per run on a Mac,
      # never on the Linux rule; which slot dirs it was asked to ensure.
      job_token_factory: ->(ui) {
        token_uis << ui
        RecordingJobGhToken.new(ensured: token_ensured, slot_order: slot_order)
      },
      # What `--role` names, over the loader a reference or an address is
      # read through (the default answers nothing, so a test about either
      # says what it reads) and the same lock the reach check reads, whose
      # pin of the declaring project names the series a reference reads at.
      role_resolver: Dev::Cli::RoleResolver.new(loader: role_address_loader, lock_reader: ->(_root) { pins }),
      # The registration record (dev#959): built once per run for the
      # enrollments' owner; which slot dirs it was written to, with what.
      registration_writer_factory: ->(writer_user) {
        registration_users << writer_user&.name
        RecordingRegistrationWriter.new(registrations: registrations, slot_order: slot_order)
      },
    )
    Harness.new(command: command, wirings: wirings, events: events, out: out,
      torn_down: torn_down, ui: ui, factory_uis: factory_uis, reach_roots: reach_roots, identities: identities,
      hook_removals: hook_removals, hook_users: hook_users, token_ensured: token_ensured, token_uis: token_uis, slot_order: slot_order,
      references: role_address_loader, registrations: registrations, registration_users: registration_users, scratch: scratch)
  end

  # The role address loader's seam: answers each address with the
  # addressed declaration a test canned for it and records what it was
  # asked. gh is never reached.
  class FakeRoleAddressLoader < Dev::Cli::RoleAddressLoader
    attr_reader :loads

    def initialize(answers)
      super()
      @answers = answers
      @loads = []
    end

    def load(address)
      @loads << address
      @answers.fetch(address)
    end
  end

  # A setup that records its `run` into the harness's `events` and answers
  # the dir, name and scope it was built for; the ceremony itself never runs.
  class RecordingSetup < Dev::RunnerSetup
    def initialize(dir:, hostname:, scope:, events:)
      @dir = dir
      @hostname = hostname
      @scope = scope
      @events = events
    end

    def run
      @events << [:run]
    end

    def resolve_dir
      @dir
    end

    def resolve_name
      @hostname
    end

    def resolve_scope
      @scope
    end
  end

  # The engine step, recording each provision (the hint's cpus and memory)
  # into the harness's `events`, beside the identity's — for tests about
  # whether and when register brings the engine up.
  class RecordingEngineProvisioner < Dev::EngineProvisioner
    def initialize(events:)
      @events = events
    end

    def provision!(resources:)
      @events << [:engine, resources&.cpus, resources&.memory_gib]
    end
  end

  # The retired hook's migration, recording which slot dirs it was asked
  # to clean and where that fell among the per-slot steps.
  class RecordingRetiredJobHook < Dev::RetiredJobHook
    def initialize(removals:, slot_order:)
      @removals = removals
      @slot_order = slot_order
    end

    def remove!(runner_dir:)
      @removals << runner_dir
      @slot_order << [:hook, runner_dir]
    end
  end

  # The jobs' gh credential, recording which slot dirs it was asked to
  # ensure and where that fell among the per-slot steps; nothing is asked.
  class RecordingJobGhToken < Dev::JobGhToken
    def initialize(ensured: [], slot_order: [])
      @ensured = ensured
      @slot_order = slot_order
    end

    def ensure!(runner_dir:)
      @ensured << runner_dir
      @slot_order << [:token, runner_dir]
    end
  end

  # The registration's writer, recording each slot dir it was asked to
  # write and the record, and where that fell among the per-slot steps.
  class RecordingRegistrationWriter < Dev::SlotRegistration::Writer
    def initialize(registrations: [], slot_order: [])
      @registrations = registrations
      @slot_order = slot_order
    end

    def write!(registration, runner_dir:)
      @registrations << [runner_dir, registration]
      @slot_order << [:registration, runner_dir]
    end
  end

  # The runner user as register sees it — a real one, with a name, a home
  # and a path — whose converge and login steps do nothing: a test about
  # either scripts it on the instance.
  class FakeRunnerUser < Dev::RunnerUser
    def initialize(name:, home:)
      super(name: name, home_of: ->(_user) { home }, brew: nil, path: "/opt/brew/bin:/usr/bin", tap: nil, operator: "human", ui: RecordingUi.new)
    end

    def converge!; end

    def ensure_gh_authenticated!; end
  end

  # A job identity recording the lifecycle a register run drives into
  # `events`: the converge, the engine step (only where the served repo
  # pins an image) and each slot's after-enroll. A typed fake: JobIdentity
  # is abstract over the platform steps, which register never reaches.
  #
  # @param events [Array<Array>] the harness's event log
  # @return [Dev::JobIdentity]
  def recorded_identity(events)
    identity = typed_mock(Dev::JobIdentity)
    identity.define_singleton_method(:converge!) { events << [:converge] }
    identity.define_singleton_method(:ensure_engine!) do |cpus: nil, memory_gib: nil, disk_gib: nil|
      events << [:engine_up, cpus, memory_gib, disk_gib]
    end
    identity.define_singleton_method(:after_enroll!) { |runner_dir:, slot:| events << [:after_enroll, runner_dir, slot] }
    identity
  end

  # A checkout whose VERSION reads `version`: what a grouped role binds
  # its pins to (the series, `v<major>`). Returns the project root, the
  # caller's to remove.
  def declaring_checkout(version:)
    root = Dir.mktmpdir("runner-declaring-checkout-")
    File.write(File.join(root, Dev::Lifecycle::ProjectVersion::FILE_NAME), "#{version}\n")
    root
  end

  # The command with its default wiring but the host rule answered off (a
  # Mac with no runner user): usage and flags do not depend on the host,
  # and the host-probe guard refuses the default that would read it.
  def usage_command
    Dev::Cli::Builtins::RunnerRegisterCommand.new(runner_user_factory: ->(_ui) { nil })
  end

  # `dev runner up`'s implementation with its default wiring but the
  # seams the host-probe guard refuses answered off (no data root step,
  # no WSL side, no agent provider configured, no fleet joined) — and, when a test says
  # so, the host rule too; the rest (RunnerUser.for_host, HostReach,
  # JobIdentity.for_host, RunnerDiscovery) is the defaults, intercepted
  # at their construction.
  def platform_free_runner_host(records_dir, runner_user: :host_rule)
    ->(ui) {
      seams = { ui: ui, data_root_provisioner: nil, wsl_runner_host: nil, agent_provider: -> {}, host_records: no_host_records(records_dir) }
      seams[:runner_user_factory] = ->(_ui) { runner_user } unless runner_user == :host_rule
      Dev::RunnerHost.new(**seams)
    }
  end

  # A host that joined no fleet: its records live in an empty dir under
  # the caller's `dir`, never this machine's (dev#1208).
  def no_host_records(dir)
    Dev::Fleet::HostRecord::Store.new(dir: File.join(dir, "fleets"))
  end

  # A .runner record the way config.sh writes it (UTF-8 BOM + JSON).
  # `agent_id` is the registration's id (.runner agentId) — what GitHub's
  # `Runner#id` is compared with to tell this family's own registration
  # from a look-alike (dev#565); 0 by default, an id no registry double
  # here hands out, so a test that means "own" says the id. `pool` is the
  # runner group the registration joined (.runner poolName) — what tells a
  # lost enrollment's family; Default unless a test says so.
  def write_runner(home, dir_name, scope:, name:, agent_id: 0, pool: "Default")
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => agent_id, "agentName" => name, "poolName" => pool, "gitHubUrl" => "https://github.com/#{scope}" }
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    dir
  end

  # The record an earlier register run left beside a slot's `.runner`
  # (SlotRegistration::FILE), naming the confined identity it gave this host.
  def write_registration(dir, role: "ue-farm", confined_as:)
    registration = Dev::SlotRegistration.new(
      checkout: "/tmp/runner-test", repo: "d3mlabs/cellbound-3d", org: false, role: role, repo_given: false,
      confined_as: confined_as, dev_version: Dev::Version.current,
    )
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
  end

  # The orchestrator pool as plans#55 enrolled it on the box: `count` slots
  # in `actions-runner-ai-orchestrator[-n]` named `<hostname>[-n]`, their
  # records in the ai-orchestrator pool, each known to GitHub as an online
  # orchestrator. Returns the registry's map.
  def pool_runners(home, count:, hostname:)
    (1..count).to_h do |slot|
      suffix = slot == 1 ? "" : "-#{slot}"
      write_runner(home, "actions-runner-ai-orchestrator#{suffix}", scope: "d3mlabs", name: "#{hostname}#{suffix}", agent_id: slot, pool: "ai-orchestrator")
      [["d3mlabs", "#{hostname}#{suffix}"], Dev::RunnerRegistry::Runner.new(id: slot, custom_labels: ["ai-orchestrator"], status: "online")]
    end
  end

  # A jobs' credential that does nothing: for tests about another seam
  # on a host with no runner user, where the real one would ask.
  def no_op_job_token
    RecordingJobGhToken.new
  end

  def no_op_registration_writer
    RecordingRegistrationWriter.new
  end

  def fake_runner_user(name:, home:)
    FakeRunnerUser.new(name: name, home: home)
  end

  # For a command built without a harness: a context whose Ui is never asked.
  def build_context(name:, engine: nil, root: "/tmp/runner-test", runner_roles: {})
    Dev::Cli::ExecutionContext.new(
      ui: RecordingUi.new,
      project: Dev::Cli::ProjectContext.new(name: name, root: Pathname.new(root), engine: engine, runner_roles: runner_roles),
    )
  end

  # A checkout whose lock pins one image: the container fact, as the
  # commands read it (ProjectImages#containerized?). The caller removes it.
  def image_checkout
    root = Dir.mktmpdir("runner-image-checkout-")
    pin = Dev::Deps::Dependency.new(
      name: "snappy-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
        "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
      },
    )
    Dev::Deps::LockfileStore.new(dir: Pathname(root)).write(Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new([pin])))
    root
  end

  def projectless_context
    Dev::Cli::ExecutionContext.new(ui: RecordingUi.new)
  end
end

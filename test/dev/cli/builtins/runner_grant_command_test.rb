# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/runner_grant_command"
require "dev/cli/execution_context"
require "dev/cli/role_address_loader"
require "dev/cli/role_resolver"
require "dev/enrolled_runner"
require "dev/lifecycle/project_version"
require "dev/operator_access"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_groups"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/runner_user"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "support/recording_ui"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerGrantCommandTest < Minitest::Test
  include SorbetHelper

  # The GitHub boundary as grant reads and writes it: the org's groups by
  # name, each group's selected repos, the repos themselves (private, with
  # a derived id, unless named), the scopes the login is refused at — and
  # every read and write, in order.
  class GroupRegistry
    attr_reader :reads, :writes

    def initialize(groups: {}, selections: {}, repositories: {}, refused: [])
      @groups = groups
      @selections = selections
      @repositories = repositories
      @refused = refused
      @reads = []
      @writes = []
    end

    def grant_all!
      @refused.clear
    end

    def group(org:, name:)
      @reads << [:group, org, name]
      if @refused.include?(org)
        raise Dev::RunnerRegistry::QueryError, "could not list at #{org}: gh: You must be an org admin (HTTP 403)"
      end

      @groups[[org, name]]
    end

    def repository(repo)
      @reads << [:repository, repo]
      @repositories[repo] || Dev::RunnerRegistry::Repository.new(id: repo.sum, full_name: repo, visibility: "private")
    end

    def group_repositories(org:, group_id:)
      @reads << [:selection, org, group_id]
      @selections.fetch([org, group_id], [])
    end

    def select_group_repositories!(org:, group_id:, repository_ids:)
      @writes << [:select, org, group_id, repository_ids]
    end

    def update_group!(org:, group_id:, selected_workflows:, visibility: nil, allows_public_repositories: nil)
      @writes << [:update, org, group_id, visibility, allows_public_repositories, selected_workflows]
    end
  end

  # The role address loader's seam: answers each address from a table and
  # records what it was asked. gh is never reached.
  class CannedLoader < Dev::Cli::RoleAddressLoader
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

  # ai-flow's agent role as its dev.yml declares it, read at its series
  # tag v2 of a 2.4.1; the group that declaration obliges, as GitHub has
  # it once a host registered the pool; and an adopter's reference to it.
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: %w[ai-ask ai-edit], group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  ADDRESSED_AGENT = Dev::RunnerRole::AddressedDeclaration.new(address: AGENT_ADDRESS, repo: AGENT_ADDRESS.repo, ref: "v2", version: "2.4.1", declaration: AGENT_DECLARATION)
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")
  BUILDER_REFERENCE = Dev::RunnerRole::Reference.new(name: "builder", declaring_repo: "d3mlabs/forge")
  PINS = ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2"].freeze
  # A role with no group: a repo's own fleet.
  FARM_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/unreal-engine:ue-farm")
  FARM = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
  ADDRESSED_FARM = Dev::RunnerRole::AddressedDeclaration.new(address: FARM_ADDRESS, repo: FARM_ADDRESS.repo, ref: "v1", version: "1.2.0", declaration: FARM)

  # A human's pool: made in the org's settings, which no dev.yml declares
  # and dev never pins — unpinned unless the human pinned it there.
  BUILDER_PINS = ["d3mlabs/forge/.github/workflows/build.yml@refs/heads/main"].freeze

  class << self
    def ai_flow_group(pinned: true, visibility: "selected", allows_public: false)
      Dev::RunnerRegistry::Group.new(
        id: 7, name: "ai-flow", visibility: visibility, allows_public_repositories: allows_public,
        restricted_to_workflows: pinned, selected_workflows: pinned ? PINS : [],
      )
    end

    def builders_group(pinned: false)
      Dev::RunnerRegistry::Group.new(
        id: 9, name: "builders", visibility: "selected", allows_public_repositories: false,
        restricted_to_workflows: pinned, selected_workflows: pinned ? BUILDER_PINS : [],
      )
    end
  end

  # --- traits -------------------------------------------------------------

  test "traits: a visible Environment leaf that never stamps, an optional repo and an optional group id, --role and --revoke (and the retired --group), each described" do
    Given
    command = Dev::Cli::Builtins::RunnerGrantCommand.new

    Expect
    command.hidden? == false
    command.category == Dev::Cli::Command::Category::Environment
    command.stamps? == false
    command.desc.lines.first.strip == "Let a repository use a runner group, or take it out (--revoke)"
    command.synopsis == "[<owner/repo>] [<org>:<group>]"
    command.positionals.map(&:placeholder) == ["<repo>", "<group>"]
    command.positionals.all?(&:optional?)
    command.flags.map(&:name) == ["--role", "--group", "--revoke"]
    command.flags.none? { |flag| flag.desc.empty? }
  end

  test "tab completes the group positional offline from this host's enrollments: each org and each org group, the runner user's home scanned too; nothing once an id is typed" do
    Given "an agent slot in ai-flow under the operator's home, a human pool's slot in builders under the runner user's, a repo-scoped slot beside them"
    home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(runner_home, "actions-runner-builders", scope: "d3mlabs", name: "box-builders", pool: "builders")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    runner_user = Dev::RunnerUser.new(name: "runner", home_of: ->(_user) { runner_home }, brew: nil, path: "/usr/bin", tap: nil, operator: "human", ui: Dev::NoUi.new(out: StringIO.new))
    command = Dev::Cli::Builtins::RunnerGrantCommand.new(discovery: Dev::RunnerDiscovery.new(home: home), runner_user_factory: ->(_ui) { runner_user })

    Expect
    command.completions([]).sort == ["d3mlabs", "d3mlabs:ai-flow", "d3mlabs:builders"]
    command.completions(["d3mlabs/plans"]).sort == ["d3mlabs", "d3mlabs:ai-flow", "d3mlabs:builders"]
    command.completions(["d3mlabs:ai-flow"]) == []

    Cleanup
    FileUtils.rm_rf([home, runner_home])
  end

  test "the default host rule is RunnerUser.for_host, asked for this host's runner user when the completions are read" do
    Given "discovery over an empty home, the host rule intercepted at its platform seam"
    empty_home = Dir.mktmpdir("operator-home-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)

    When "grant is built with every default and its completions read (built here, not in Given: the Then interactions arm before When, and the discovery default is taken at construction — built earlier it scans this machine's home)"
    command = Dev::Cli::Builtins::RunnerGrantCommand.new
    candidates = command.completions([])

    Then "no runner user resolved (a Mac): the operator's home alone is scanned, and it is empty"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: instance_of(Dev::NoUi)) >> nil
    candidates == []

    Cleanup
    FileUtils.rm_rf(empty_home)
  end

  # --- the grant ------------------------------------------------------------

  test "grant <repo> --role <address> from no checkout: the declaration read at its series tag, the login probed at the org first, the repo selected into the role's group" do
    Given "the ai-flow group registered at d3mlabs, selecting ai-flow alone"
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group },
      selections: { ["d3mlabs", 7] => [Dev::RunnerRegistry::GroupRepository.new(id: 100, full_name: "d3mlabs/ai-flow")] },
    )
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/homebrew-d3mlabs", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then "one write: the selection whole, with the repo added; the declaring repo's kind read before the login was probed; the checkout never asked"
    registry.writes == [[:select, "d3mlabs", 7, [100, "d3mlabs/homebrew-d3mlabs".sum]]]
    registry.reads == [
      [:repository, "d3mlabs/ai-flow"], [:group, "d3mlabs", "Default"], [:group, "d3mlabs", "ai-flow"],
      [:selection, "d3mlabs", 7], [:repository, "d3mlabs/homebrew-d3mlabs"],
    ]
    harness.loader.loads == [AGENT_ADDRESS]
    harness.repo_asked == []
    harness.out.string.include?("Admitting d3mlabs/homebrew-d3mlabs to group 'ai-flow' (with d3mlabs/ai-flow)")
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("drifted") }
  end

  test "bare grant from a checkout referencing one role: the checkout's repo, the pool the reference names" do
    Given "plans' checkout, `agent: { from: d3mlabs/ai-flow }`, gh resolving it to d3mlabs/plans"
    registry = GroupRegistry.new(groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group })
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT), repo: "d3mlabs/plans")

    When
    harness.command.call(args: no_args, context: harness.checkout(runner_roles: { "agent" => AGENT_REFERENCE }))

    Then
    registry.writes == [[:select, "d3mlabs", 7, ["d3mlabs/plans".sum]]]
    harness.repo_asked == [:asked]
    harness.loader.loads == [AGENT_ADDRESS]
    harness.out.string.include?("Admitting d3mlabs/plans to group 'ai-flow' (with no other repo)")
  end

  test "--role <name> from the declaring checkout binds the declaration from the tree: the group at the checkout's org, nothing read through gh for it" do
    Given "ai-flow's own checkout at 2.4.1, granting homebrew-d3mlabs"
    root = Dir.mktmpdir("grant-ai-flow-")
    File.write(File.join(root, Dev::Lifecycle::ProjectVersion::FILE_NAME), "2.4.1\n")
    registry = GroupRegistry.new(groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group })
    harness = build_harness(registry: registry, repo: "d3mlabs/ai-flow")

    When
    harness.command.call(
      args: parsed_args(harness.command, ["d3mlabs/homebrew-d3mlabs", "--role", "agent"]),
      context: harness.checkout(runner_roles: { "agent" => AGENT_DECLARATION }, root: root),
    )

    Then
    registry.writes == [[:select, "d3mlabs", 7, ["d3mlabs/homebrew-d3mlabs".sum]]]
    harness.loader.loads == []
    harness.repo_asked == [:asked]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a repo the group already selects is a no-op said with its glyph" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group },
      selections: { ["d3mlabs", 7] => [Dev::RunnerRegistry::GroupRepository.new(id: 5, full_name: "d3mlabs/Plans")] },
    )
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    registry.writes == []
    harness.out.string.include?("✓ d3mlabs/plans may use group 'ai-flow'")
  end

  test "a public repo into the pinned group turns on allows_public_repositories (pins riding along), then is selected" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group },
      repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") },
    )
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/dev", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    registry.writes == [[:update, "d3mlabs", 7, nil, true, PINS], [:select, "d3mlabs", 7, [100]]]
  end

  test "a public repo into a group the console unpinned is refused — the one rule, in RunnerGroups — and no drift is said: what the group pins is its owner's, not the role's" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group(pinned: false) },
      repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") },
    )
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/dev", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    error = raises Dev::RunnerGroups::UnpinnedGroupError
    error.message.include?("d3mlabs/dev is public and group 'ai-flow' is not pinned to any workflow")
    registry.writes == []
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("drifted") }
  end

  test "--revoke takes the repo out of the selection, written whole" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group },
      selections: { ["d3mlabs", 7] => [
        Dev::RunnerRegistry::GroupRepository.new(id: 100, full_name: "d3mlabs/ai-flow"),
        Dev::RunnerRegistry::GroupRepository.new(id: 5, full_name: "d3mlabs/plans"),
      ] },
    )
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent", "--revoke"]), context: harness.projectless_context)

    Then
    registry.writes == [[:select, "d3mlabs", 7, [100]]]
    harness.out.string.include?("Excluding d3mlabs/plans from group 'ai-flow' (left: d3mlabs/ai-flow)")
  end

  test "--revoke from a group open to every repo is RunnerGroups' refusal: a selection cannot narrow it" do
    Given
    registry = GroupRegistry.new(groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group(visibility: "all") })
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent", "--revoke"]), context: harness.projectless_context)

    Then
    error = raises Dev::RunnerGroups::Error
    error.message.include?("open to every repo at d3mlabs")
    registry.writes == []
  end

  # --- a group by its id ----------------------------------------------------

  test "grant <repo> <org>:<group> from no checkout: the group at its org, no declaration read, the login probed first, the repo selected" do
    Given "a human's pool 'builders' at d3mlabs, made in the org's settings and selecting forge alone"
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "builders"] => self.class.builders_group },
      selections: { ["d3mlabs", 9] => [Dev::RunnerRegistry::GroupRepository.new(id: 200, full_name: "d3mlabs/forge")] },
    )
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/homebrew-d3mlabs", "d3mlabs:builders"]), context: harness.projectless_context)

    Then "one write; the repo's kind read before the probe; no address loaded, the checkout never asked, no drift said"
    registry.writes == [[:select, "d3mlabs", 9, [200, "d3mlabs/homebrew-d3mlabs".sum]]]
    registry.reads == [
      [:repository, "d3mlabs/homebrew-d3mlabs"], [:group, "d3mlabs", "Default"], [:group, "d3mlabs", "builders"],
      [:selection, "d3mlabs", 9], [:repository, "d3mlabs/homebrew-d3mlabs"],
    ]
    harness.loader.loads == []
    harness.repo_asked == []
    harness.out.string.include?("Admitting d3mlabs/homebrew-d3mlabs to group 'builders' (with d3mlabs/forge)")
    harness.ui.rows.none? { |_kind, text, _depth| text.include?("drifted") }
  end

  test "a group id from a checkout referencing a role: the id wins over the reference, the repo still the checkout's; the id may come first" do
    Given
    registry = GroupRegistry.new(groups: { ["d3mlabs", "builders"] => self.class.builders_group })
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT), repo: "d3mlabs/plans")

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs:builders"]), context: harness.checkout(runner_roles: { "agent" => AGENT_REFERENCE }))

    Then
    registry.writes == [[:select, "d3mlabs", 9, ["d3mlabs/plans".sum]]]
    harness.loader.loads == []
    harness.repo_asked == [:asked]
  end

  test "<org>:<group> --revoke takes the repo out of the named group's selection, the id before the repo as well" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "builders"] => self.class.builders_group },
      selections: { ["d3mlabs", 9] => [
        Dev::RunnerRegistry::GroupRepository.new(id: 200, full_name: "d3mlabs/forge"),
        Dev::RunnerRegistry::GroupRepository.new(id: 5, full_name: "d3mlabs/plans"),
      ] },
    )
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs:builders", "d3mlabs/plans", "--revoke"]), context: harness.projectless_context)

    Then
    registry.writes == [[:select, "d3mlabs", 9, [200]]]
    harness.out.string.include?("Excluding d3mlabs/plans from group 'builders' (left: d3mlabs/forge)")
  end

  test "a public repo into a human-made group, unpinned as they usually are, is the same RunnerGroups refusal, naming where the pin is made" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "builders"] => self.class.builders_group },
      repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") },
    )
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/dev", "d3mlabs:builders"]), context: harness.projectless_context)

    Then
    error = raises Dev::RunnerGroups::UnpinnedGroupError
    error.message.include?("d3mlabs/dev is public and group 'builders' is not pinned to any workflow")
    error.message.include?("a group made in the org's settings is pinned there, and usually is not")
    registry.writes == []
  end

  test "a public repo into a human-made group a human did pin is admitted" do
    Given
    registry = GroupRegistry.new(
      groups: { ["d3mlabs", "builders"] => self.class.builders_group(pinned: true) },
      repositories: { "d3mlabs/dev" => Dev::RunnerRegistry::Repository.new(id: 100, full_name: "d3mlabs/dev", visibility: "public") },
    )
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/dev", "d3mlabs:builders"]), context: harness.projectless_context)

    Then
    registry.writes == [[:update, "d3mlabs", 9, nil, true, BUILDER_PINS], [:select, "d3mlabs", 9, [100]]]
  end

  test "an id naming a group the org lacks is RunnerGroups' refusal — a human's pool is made in the org's settings; nothing written" do
    Given
    registry = GroupRegistry.new
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "d3mlabs:builders"]), context: harness.projectless_context)

    Then
    error = raises Dev::RunnerGroups::NoSuchGroupError
    error.message.include?("d3mlabs has no runner group named 'builders'")
    error.message.include?("create it under the org's Actions settings (Runner groups)")
    registry.writes == []
  end

  test "a group id at a user account is refused before the login is probed: no org holds a group" do
    Given
    registry = GroupRegistry.new(
      repositories: { "JPDuchesne/snappy" => Dev::RunnerRegistry::Repository.new(id: 3, full_name: "JPDuchesne/snappy", visibility: "private", owner_type: "User") },
    )
    harness = build_harness(registry: registry)

    When
    harness.command.call(args: parsed_args(harness.command, ["JPDuchesne/snappy", "JPDuchesne:builders"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::UserAccountError
    error.message.include?("JPDuchesne is a user account: it has no runner groups, so there is no 'builders' for JPDuchesne/snappy")
    registry.reads == [[:repository, "JPDuchesne/snappy"]]
  end

  test "--role and a group id together are refused — one group, two spellings; nothing read" do
    Given
    harness = build_harness(loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(
      args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent", "d3mlabs:builders"]),
      context: harness.projectless_context,
    )

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::RoleAndGroupError
    error.message.include?("--role d3mlabs/ai-flow:agent and d3mlabs:builders both name the group")
    harness.registry.reads == []
    harness.loader.loads == []
  end

  test "a repo of another owner than the id's org is refused before anything is read: an org's group selects its own repos" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["JPDuchesne/snappy", "d3mlabs:builders"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::RepoNotInOrgError
    error.message.include?("JPDuchesne/snappy is not d3mlabs's")
    harness.registry.reads == []
  end

  test "an id that is not a group's is refused naming its kind — #{what}; nothing read" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", id]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::NotAGroupIdError
    error.message.include?(says)
    harness.registry.reads == []

    Where
    what                | id                              | says
    "a family id"       | "d3mlabs:ai-flow:agent"         | "d3mlabs:ai-flow:agent names a family — grant takes a group, `<org>:<group>` (d3mlabs:ai-flow)"
    "a slot id"         | "d3mlabs:ai-flow:agent:2"       | "d3mlabs:ai-flow:agent:2 names a slot — grant takes a group, `<org>:<group>` (d3mlabs:ai-flow)"
    "a repo-scoped one" | "d3mlabs/ai-flow:agent"         | "d3mlabs/ai-flow:agent names a family — grant takes a group, `<org>:<group>`"
  end

  test "--group <name>, the id's former spelling, is refused naming the id form; nothing read" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--group", "builders"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::GroupFlagRetiredError
    error.message.include?("--group builders is retired — the group is its id, `<org>:<group>`, in the positionals: dev runner grant <owner/repo> <org>:builders")
    harness.registry.reads == []
  end

  # --- refusals --------------------------------------------------------------

  test "the operator's login is probed before the group is read or written: refused and headless, the fix is named and nothing is touched" do
    Given "a login d3mlabs refuses, no terminal"
    registry = GroupRegistry.new(groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group }, refused: ["d3mlabs"])
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    _ * harness.ui.confirm >> false
    error = raises Dev::OperatorAccess::RefusedError
    error.message.include?("gh auth refresh -h github.com -s admin:org")
    error.message.include?("then re-run dev runner grant.")
    registry.writes == []
    registry.reads.none? { |read| read == [:group, "d3mlabs", "ai-flow"] }
  end

  test "at a terminal the refusal offers the refresh; granted, the grant goes on" do
    Given
    registry = GroupRegistry.new(groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group }, refused: ["d3mlabs"])
    refreshed = []
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT), refresher: ->(scope) {
      refreshed << scope
      registry.grant_all!
      true
    })

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    _ * harness.ui.confirm >> true
    refreshed == ["admin:org"]
    registry.writes == [[:select, "d3mlabs", 7, ["d3mlabs/plans".sum]]]
  end

  test "a group the org does not have yet is refused naming its owner as the one who makes it, and the register that admits; nothing written" do
    Given "ai-flow's declaration, but the fleet has not made the pool"
    registry = GroupRegistry.new
    harness = build_harness(registry: registry, loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::PoolNotRegisteredError
    error.message == "d3mlabs has no runner group 'ai-flow' — the agent pool is not made yet. The group is its owner's to make, pinned " \
      "from the fleet's pools file (plans#105); `dev runner register --role d3mlabs/ai-flow:agent` on a host then admits " \
      "d3mlabs/ai-flow, and grant the rest"
    registry.writes == []
  end

  test "a role in no group has no access to grant: refused before the login is probed" do
    Given
    registry = GroupRegistry.new
    harness = build_harness(registry: registry, loader: CannedLoader.new(FARM_ADDRESS => ADDRESSED_FARM))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "d3mlabs/unreal-engine:ue-farm"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::UngroupedRoleError
    error.message.include?("runner role 'ue-farm' (d3mlabs/unreal-engine:ue-farm) sits in no runner group")
    error.message.include?("d3mlabs/unreal-engine's own")
    registry.reads == []
  end

  test "a grouped role declared by a user account's project is refused: no org holds the group" do
    Given
    address = Dev::RunnerRole::Address.parse("JPDuchesne/snappy:agent")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: address, repo: address.repo, ref: "v1", version: "1.0.0", declaration: AGENT_DECLARATION)
    registry = GroupRegistry.new(
      repositories: { "JPDuchesne/snappy" => Dev::RunnerRegistry::Repository.new(id: 3, full_name: "JPDuchesne/snappy", visibility: "private", owner_type: "User") },
    )
    harness = build_harness(registry: registry, loader: CannedLoader.new(address => read))

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "JPDuchesne/snappy:agent"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::UserAccountError
    error.message.include?("JPDuchesne is a user account: it has no runner groups to hold 'ai-flow'")
    registry.reads == [[:repository, "JPDuchesne/snappy"]]
  end

  test "no repo and no checkout is refused naming the positional; nothing read" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["--role", "d3mlabs/ai-flow:agent"]), context: harness.projectless_context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::UnnamedRepoError
    error.message.include?("dev runner grant <owner/repo>")
    harness.registry.reads == []
    harness.loader.loads == []
  end

  test "no --role or group id is refused when nothing implies a group — #{what}; nothing read" do
    Given
    harness = build_harness
    context = runner_roles ? harness.checkout(runner_roles: runner_roles) : harness.projectless_context

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans"]), context: context)

    Then
    error = raises Dev::Cli::Builtins::RunnerGrantCommand::UnnamedRoleError
    error.message.include?(names)
    error.message.include?("<org>:<group>") == names_group
    harness.registry.reads == []
    harness.loader.loads == []

    Where
    what                             | runner_roles                                                   | names                                                                | names_group
    "outside a checkout"             | nil                                                            | "--role owner/repo:<name> (--role d3mlabs/ai-flow:agent)"            | true
    "a checkout referencing no role" | { "ue-farm" => FARM }                                          | "references no role"                                                 | true
    "a checkout referencing two"     | { "agent" => AGENT_REFERENCE, "builder" => BUILDER_REFERENCE } | "references 2 roles (d3mlabs/ai-flow:agent, d3mlabs/forge:builder)"  | false
  end

  test "a repo that is not owner/repo, and a second repo or id, are refused before anything is read" do
    Given
    harness = build_harness(loader: CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT))

    When
    harness.command.call(args: parsed_args(harness.command, words), context: harness.projectless_context)

    Then
    raises error
    harness.registry.reads == []
    harness.loader.loads == []

    Where
    words                                                          | error
    ["plans", "--role", "d3mlabs/ai-flow:agent"]                   | Dev::EnrolledRunner::MalformedRepoError
    ["d3mlabs/plans", "d3mlabs/dev", "--role", "d3mlabs/ai-flow:agent"] | ArgumentError
    ["d3mlabs/plans", "d3mlabs:builders", "d3mlabs:ai-flow"]       | ArgumentError
    ["d3mlabs/plans", "d3mlabs:"]                                  | Dev::RunnerFamily::Id::MalformedIdError
  end

  test "a --role name the checkout does not state is the resolver's refusal" do
    Given
    harness = build_harness

    When
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs/plans", "--role", "reviewer"]), context: harness.checkout(runner_roles: {}))

    Then
    raises Dev::Cli::RoleResolver::UndeclaredRoleError
    harness.registry.reads == []
  end

  test "the default repo resolver asks RunnerSetup.current_repo — the one gh seam" do
    Given "a bare grant with default wiring from plans' checkout, gh answering at RunnerSetup's seam"
    registry = GroupRegistry.new(groups: { ["d3mlabs", "ai-flow"] => self.class.ai_flow_group })
    loader = CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)
    ui = RecordingUi.new(out: StringIO.new)
    context = Dev::Cli::ExecutionContext.new(
      ui: ui,
      project: Dev::Cli::ProjectContext.new(name: "Plans", root: Pathname.new("/tmp/grant-test"), engine: nil, runner_roles: { "agent" => AGENT_REFERENCE }),
    )

    When
    command = Dev::Cli::Builtins::RunnerGrantCommand.new(role_resolver: Dev::Cli::RoleResolver.new(loader: loader))
    command.call(args: no_args, context: context)

    Then "the repo came from gh and the grant was written through the one registry"
    1 * Dev::RunnerRegistry.new >> registry
    1 * Dev::RunnerSetup.current_repo >> "d3mlabs/plans"
    registry.writes == [[:select, "d3mlabs", 7, ["d3mlabs/plans".sum]]]
  end

  private

  Harness = Struct.new(:command, :registry, :ui, :out, :loader, :repo_asked, keyword_init: true) do
    # A checkout declaring or referencing `runner_roles`, carrying this harness's Ui.
    def checkout(runner_roles:, root: "/tmp/grant-test")
      Dev::Cli::ExecutionContext.new(
        ui: ui,
        project: Dev::Cli::ProjectContext.new(name: "Plans", root: Pathname.new(root), engine: nil, runner_roles: runner_roles),
      )
    end

    def projectless_context
      Dev::Cli::ExecutionContext.new(ui: ui)
    end
  end

  # A `.runner` record the way config.sh writes it, naming its pool — what
  # the completions read ids from.
  def write_runner(home, dir_name, scope:, name:, pool: nil)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => 1, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    dir
  end

  # The command over recording seams: the registry fake, the loader an
  # address is read through (answering nothing unless a test says), the
  # checkout's repo as gh would answer it (and whether it was asked), a
  # RecordingUi over `out` (plain tier, so `out.string` reads every line).
  def build_harness(registry: GroupRegistry.new, loader: CannedLoader.new({}), repo: "d3mlabs/plans", refresher: ->(_scope) { raise "no refresh expected" })
    repo_asked = []
    out = StringIO.new
    ui = RecordingUi.new(out: out)
    command = Dev::Cli::Builtins::RunnerGrantCommand.new(
      registry: registry,
      refresher: refresher,
      role_resolver: Dev::Cli::RoleResolver.new(loader: loader),
      repo_resolver: -> {
        repo_asked << :asked
        repo
      },
    )
    Harness.new(command: command, registry: registry, ui: ui, out: out, loader: loader, repo_asked: repo_asked)
  end
end

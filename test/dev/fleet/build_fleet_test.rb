# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"
require "dev/cli/builtins/build_command"
require "dev/cli/dispatch_resolver"
require "dev/cli/host_rule"
require "dev/cli/lifecycle_executor"
require "dev/cli/lock_installer"
require "dev/cli/placement"
require "dev/cli/role_archive_loader"
require "dev/cli/target_demand"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_placement"
require "dev/cli/target_selector"
require "dev/deps/dependency"
require "dev/deps/gh_integration"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/deps/registry"
require "dev/enrolled_runner_lookup"
require "dev/fleet/deploy_workflow"
require "dev/fleet/locked_roles"
require "dev/fleet/plan"
require "dev/fleet/repository_visibility"
require "dev/host_environment"
require "dev/lifecycle"
require "dev/lifecycle/series"
require "dev/settings"
require "dev/version"
require "support/recording_ui"
require "support/scripted_remote"

# `dev build fleet` end to end through the LifecycleExecutor: a fixture
# fleet repo (pools file, VERSION, a lock pinning ai-flow's roles
# archive), the archive published in a real store as `dev deps install`
# leaves it, the real archive grammar. GitHub is the one boundary faked:
# which repos are public.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::BuildFleetTest < Minitest::Test
  include SorbetHelper

  POOLS = <<~YAML
    d3mlabs:
      ai-flow:
        workflows:
          - ai-flow: .github/workflows/ai-commands.yml
          - dev: .github/workflows/dev-plan-body.yml
        reviewer:
          role: ai-flow:reviewer
          repos: [d3mlabs/dev, d3mlabs/plans]
          hosts: { JPSFF: 3, mac1: 1 }
      agents:
        agent:
          role: agent
          labels: [ai-build]
          repos: [d3mlabs/dev]
          hosts: { mac1: 2 }
      ue-hosted:
        build-host:
          labels: [ue-hosted]
          repos: [d3mlabs/private-game]
          hosts: { JPSFF: 1 }
    d3mlabs/cellbound-3d:
      build-host:
        labels: [cellbound-3d]
        hosts: { JPSFF: 1 }
    hosts:
      JPSFF: { wsl_memory: 48GB }
      mac1: {}
  YAML

  REVIEWER_YML = <<~YAML
    labels: [ai-ask, ai-edit]
    confined: true
  YAML

  # The running dev's series: what a `dev:` entry is pinned at.
  DEV_SERIES = Dev::Lifecycle::Series.of(Dev::Version.current)

  EXPECTED_PLAN = <<~YAML.freeze
    ---
    schema: 2
    generation:
      fleet: d3mlabs/fleet
      version: 2.4.0
      roles:
        ai-flow:
          repo: d3mlabs/ai-flow
          version: 1.3.0
    hosts:
      JPSFF:
        kind: bare-metal
        management: d3mlabs/fleet:fleet
        wsl_memory: 48GB
        families:
          d3mlabs/cellbound-3d:build-host:
            slots: 1
            role:
              labels:
              - cellbound-3d
              confined: false
          d3mlabs:ai-flow:reviewer:
            slots: 3
            role:
              address: ai-flow:reviewer@1.3.0
              labels:
              - ai-ask
              - ai-edit
              confined: true
          d3mlabs:ue-hosted:build-host:
            slots: 1
            role:
              labels:
              - ue-hosted
              confined: false
      mac1:
        kind: bare-metal
        management: d3mlabs/fleet:fleet
        families:
          d3mlabs:agents:agent:
            slots: 2
            role:
              labels:
              - ai-build
              confined: true
          d3mlabs:ai-flow:reviewer:
            slots: 1
            role:
              address: ai-flow:reviewer@1.3.0
              labels:
              - ai-ask
              - ai-edit
              confined: true
    groups:
      d3mlabs:agents:
        visibility: selected
        repos:
        - d3mlabs/dev
        workflows: []
      d3mlabs:ai-flow:
        visibility: selected
        repos:
        - d3mlabs/dev
        - d3mlabs/plans
        workflows:
        - d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1
        - d3mlabs/dev/.github/workflows/dev-plan-body.yml@refs/tags/#{DEV_SERIES}
      d3mlabs:ue-hosted:
        visibility: selected
        repos:
        - d3mlabs/private-game
        workflows: []
  YAML

  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  class TableVisibility < Dev::Fleet::RepositoryVisibility
    def initialize(public_repos)
      super()
      @public_repos = public_repos
    end

    def public?(repo)
      @public_repos.include?(repo)
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("build-fleet-"))
    @project = @root / "fleet"
    @project.mkpath
    (@project / "pools.yml").write(POOLS)
    (@project / "VERSION").write("2.4.0\n")
    # A fleet repo carries the workflow its deploy dispatches, as `dev
    # fleet init` leaves it; a build without it warns (tested below).
    @workflow = Dev::Fleet::DeployWorkflow.new(root: @project)
    @workflow.carried.write(refresh: Dev::Fleet::DeployWorkflow::REFRESH)
    git_origin(@project, "git@github.com:d3mlabs/fleet.git")
    @lock_store = Dev::Deps::LockfileStore.new(dir: @project.to_s)
    @lock_store.write(Dev::Deps::Lockfile.new([ai_flow_pin]))
    @artifacts = Dev::Deps::LocalStore.new(data_root: (@root / "data").to_s, job: nil)
    @out = StringIO.new
    @ui = RecordingUi.new
    @remote = ScriptedRemote.new(root: @project, ui: @ui)
    @lock_installer = typed_mock(Dev::Cli::LockInstaller)
    @lock_installer.define_singleton_method(:install) { |project:, selection:, ui:| }
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # The fixture fleet is a checkout whose `origin` names the fleet repo.
  def git_origin(root, url)
    system("git", "-C", root.to_s, "init", "-q", exception: true)
    system("git", "-C", root.to_s, "remote", "add", "origin", url, exception: true)
  end

  def ai_flow_pin
    Dev::Deps::Dependency.new(name: "ai-flow", integration: :gh, group: :project, version: "v1.3.0", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" })
  end

  # The archive as `dev deps install` leaves it.
  def install_archive(files)
    @artifacts.publish_tree(Dev::Deps::GhIntegration.tree_key(ai_flow_pin)) do |staging|
      files.each { |name, text| (staging / name).write(text) }
      staging
    end
  end

  def fleet_target(pools: Pathname.new("pools.yml"))
    Dev::Lifecycle::TargetDeclaration.new(name: "fleet", desc: "The fleet", builder: Dev::Lifecycle::BuilderSpec::Fleet.new(pools: pools))
  end

  def targets
    @targets ||= [fleet_target]
  end

  def store
    Dev::Lifecycle::Store.new(project_name: "fleet", targets: targets, data_root: (@root / "data").to_s)
  end

  def placements
    targets.to_h do |target|
      [target.name, Dev::Cli::TargetPlacement.new(declaration: target, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: Dev::Lifecycle::Platform::Linux64)]
    end
  end

  def dispatcher
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: (@root / "no-marker").to_s), inside_container: false)
    settings = Dev::Settings.new(config_path: (@root / "config.yml").to_s, system_config_path: (@root / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(host_rule: host_rule, remotes: @remote.remotes, enrolled: NoneEnrolled.new, settings: settings)
    Dev::Cli::TargetDispatcher.new(placements: placements, resolver: resolver)
  end

  def demand
    closure = Dev::Lifecycle::Closure.new(declarations: targets, lock_groups: { project: [] }, kinds: Dev::Deps::Registry.kinds)
    Dev::Cli::TargetDemand.new(declarations: targets, closure: closure, placements: placements)
  end

  def ports(public_repos: [])
    roles = Dev::Fleet::LockedRoles.new(lock_store: @lock_store, store: @artifacts, reader: Dev::Cli::RoleArchiveLoader.new)
    Dev::Lifecycle::Ports.new(project_root: @project, roles: roles, repositories: TableVisibility.new(public_repos))
  end

  def command(public_repos: [])
    Dev::Cli::Builtins::BuildCommand.new(
      selector: Dev::Cli::TargetSelector.new(declarations: targets),
      dispatcher: dispatcher,
      listing: Dev::Cli::TargetListing.new(targets: targets, dispatcher: dispatcher),
      ports: ports(public_repos: public_repos),
      store: store,
      demand: demand,
      lock_installer: @lock_installer,
      out: @out,
    )
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: @ui, project: Dev::Cli::ProjectContext.new(name: "fleet", root: @project))
  end

  def build(public_repos: [])
    verb = command(public_repos: public_repos)
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, ["fleet"]), context: context)
  end

  def stage
    store.stage_dir(Dev::Lifecycle::Target.parse("fleet", targets))
  end

  test "`dev build fleet` renders the plan into the stage: the pools file joined with the roles the lock pins, dev's builtin agent with the pool's labels, deterministic for the lock" do
    Given "ai-flow's roles archive installed at the pinned version"
    install_archive("reviewer.yml" => REVIEWER_YML)

    When
    build

    Then "and a fleet repo carrying the current render is warned of nothing"
    @out.string == "built fleet → #{stage}\n"
    (stage / Dev::Fleet::Plan::FILE_NAME).read == EXPECTED_PLAN
    @ui.rows.none? { |kind, _text, _depth| kind == :note }
  end

  test "a fleet repo whose workflow copy is stale — an older dev's render under the marker — builds, and the build warns naming `dev fleet init`" do
    Given "the archive installed; the copy as an older dev rendered it"
    install_archive("reviewer.yml" => REVIEWER_YML)
    @workflow.path.write("# carried from dev 0.0.1 — do not hand-edit; run `dev fleet init` to refresh\nname: an older render\n")

    When
    build

    Then "built all the same, the warning first"
    @out.string == "built fleet → #{stage}\n"
    @ui.rows == [[:note, "{{!}} #{@workflow.path} is behind the workflow this dev ships — run `dev fleet init` and commit the update", 0]]
  end

  test "a fleet repo without the workflow builds with a warning naming `dev fleet init`; one carrying its own (no marker) is warned of nothing" do
    Given
    install_archive("reviewer.yml" => REVIEWER_YML)

    When "built without the copy, then with a repo-owned workflow at its path"
    @workflow.path.delete
    build
    missing = @ui.rows
    @ui = RecordingUi.new
    @workflow.path.write("name: the repo's own\n")
    build

    Then
    missing == [[:note, "{{!}} #{@workflow.path} is not in the checkout — `dev deploy runners` dispatches it on every host; run `dev fleet init` and commit it", 0]]
    @ui.rows == []
  end

  test "a fleet of dev's builtin roles alone builds with no roles archive pinned or installed: nothing to read" do
    Given "a lock pinning nothing, a pools file naming only builtins"
    @lock_store.write(Dev::Deps::Lockfile.new([]))
    (@project / "pools.yml").write(<<~YAML)
      d3mlabs:
        agents:
          agent:
            role: agent
            labels: [ai-build, ai-ask]
            repos: [d3mlabs/dev]
            hosts: { mac1: 2 }
      d3mlabs/cellbound-3d:
        build-host:
          labels: [cellbound-3d]
          hosts: { mac1: 1 }
      hosts:
        mac1: {}
    YAML

    When
    build

    Then
    plan = Dev::Fleet::Plan.parse((stage / Dev::Fleet::Plan::FILE_NAME).read)
    agents = plan.hosts.first.families.find { |family| family.id.to_s == "d3mlabs:agents:agent" }
    agents.role == Dev::Fleet::Plan::Role.new(address: nil, labels: ["ai-build", "ai-ask"], confined: true)
    agents.builtin == "agent"
    agents.slots == 2
    plan.generation.roles == {}
  end

  test "a pool naming a role the pin lacks is refused at build with the line to fix" do
    Given "the archive publishes the orchestrator, not the reviewer"
    install_archive("orchestrator.yml" => "labels: [ai-orchestrator]\n")

    When
    build

    Then
    e = raises(Dev::Fleet::Planner::RoleUnreadableError)
    e.message.start_with?("pool d3mlabs:ai-flow:reviewer: `role: ai-flow:reviewer` — ai-flow's roles archive at v1.3.0 publishes no runner role 'reviewer'")
    e.message.include?("it publishes: orchestrator")
  end

  test "a public repo in an unpinned group is refused at build with the line to fix" do
    Given
    install_archive("reviewer.yml" => REVIEWER_YML)

    When
    build(public_repos: ["d3mlabs/private-game"])

    Then
    e = raises(Dev::Fleet::Planner::PublicRepoInUnpinnedGroupError)
    e.message.include?("group d3mlabs:ue-hosted: d3mlabs/private-game is public and the group admits no workflow")
    e.message.end_with?("drop d3mlabs/private-game from `repos:` of pool d3mlabs:ue-hosted:build-host")
  end

  test "a `workflows:` entry naming a project the lock does not pin is refused at build, naming the line and dependencies.rb" do
    Given
    install_archive("reviewer.yml" => REVIEWER_YML)
    (@project / "pools.yml").write(POOLS.sub("- dev: .github/workflows/dev-plan-body.yml", "- plans: .github/workflows/plan.yml"))

    When
    build

    Then
    e = raises(Dev::Fleet::Planner::UnpinnedWorkflowProjectError)
    e.message == "group d3mlabs:ai-flow: `workflows: - plans: .github/workflows/plan.yml` names plans, and the lock pins no gh release " \
      "named plans (it pins: ai-flow) — a group admits workflows of a project the fleet pins in dependencies.rb " \
      "(`gh \"<owner>/plans\", \"^1\"`), or of dev (the dev building the plan)"
  end

  test "a host with no line under hosts: is refused at build with the line to fix" do
    Given
    install_archive("reviewer.yml" => REVIEWER_YML)
    (@project / "pools.yml").write(POOLS.sub("  mac1: {}\n", ""))

    When
    build

    Then
    e = raises(Dev::Fleet::PoolsFile::UndeclaredHostError)
    e.message == "pool d3mlabs:ai-flow:reviewer: `hosts:` names mac1, which has no line under the file's `hosts:` — a host joins the " \
      "fleet there (`hosts: { mac1: {} }`), with its facts"
  end

  test "a fleet whose archive is pinned but not installed is refused naming `dev deps install`" do
    When
    build

    Then
    e = raises(Dev::Fleet::Planner::RoleUnreadableError)
    e.message == "pool d3mlabs:ai-flow:reviewer: `role: ai-flow:reviewer` — ai-flow's roles archive (d3mlabs/ai-flow at v1.3.0) is pinned " \
      "but not installed — run `dev deps install`"
  end
end

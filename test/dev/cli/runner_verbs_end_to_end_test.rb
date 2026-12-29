# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/runner_grant_command"
require "dev/cli/builtins/runner_register_command"
require "dev/cli/builtins/runner_status_command"
require "dev/cli/builtins/runner_up_command"
require "dev/cli/execution_context"
require "dev/cli/recorded_role_loader"
require "dev/cli/role_address_loader"
require "dev/cli/role_resolver"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/engine_provisioner"
require "dev/job_gh_token"
require "dev/job_identity"
require "dev/job_identity/darwin"
require "dev/lifecycle/project_version"
require "dev/retired_job_hook"
require "dev/runner_discovery"
require "dev/runner_host"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/runner_setup_config"
require "dev/runner_status"
require "dev/runner_teardown"
require "dev/slot_registration"
require "etc"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "support/recording_ui"
require "tmpdir"

# The three runner verbs end to end, on one host against one GitHub
# (plans#95's success criteria, before release): `dev runner up` and
# `dev runner register --role d3mlabs/ai-flow:agent --slots 2` from no
# checkout, `dev runner grant d3mlabs/homebrew-d3mlabs --role
# d3mlabs/ai-flow:agent` from no checkout, then `dev runner status` from
# the adopter's checkout reading `✓ granted` and `reaches: agent`. The
# boundaries are faked — GitHub's API (one stateful fake every verb reads
# and writes), config.sh (a setup that enrolls into that fake and writes
# the slot's `.runner`), the admin steps of the host and the identity, the
# host's probes under status — and everything between the verbs' argv
# and those boundaries is real: role resolution at the address, the scope
# derivation, the group contract, the registration record each slot
# keeps, discovery, and status's reading of all of it.
transform!(RSpock::AST::Transformation)
class RunnerVerbsEndToEndTest < Minitest::Test
  include SorbetHelper

  # The user this test runs as owns every slot dir it enrolls, so it plays
  # the Mac's operator every slot is expected to run as.
  ME = Etc.getpwuid(Process.uid).name
  HOST = "mac1"
  ORG = "d3mlabs"
  AI_FLOW = "d3mlabs/ai-flow"
  ADOPTER = "d3mlabs/homebrew-d3mlabs"
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("#{AI_FLOW}:agent")
  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  # ai-flow's agent role as its dev.yml declares it at 2.4.1 — read at its
  # series tag v2 by every address and reference in this test.
  AI_FLOW_AGENT = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: AGENT_LABELS, group: "ai-flow",
    confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  AI_FLOW_VERSION = "2.4.1"
  AI_FLOW_PINS = ["#{AI_FLOW}/.github/workflows/ai-commands.yml@refs/tags/v2"].freeze
  # The adopter's lock pins ai-flow at 2.4.1: its `from:` reference reads
  # the role at v2, the tag its workflows call.
  AI_FLOW_PIN = Dev::Deps::Dependency.new(
    name: "ai-flow", integration: :gh, group: :app, version: AI_FLOW_VERSION, hash: "SHA256=#{"b" * 64}", source: "c0ffee",
    metadata: { "repo" => AI_FLOW },
  )
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: AI_FLOW)
  AGENT_USER = Dev::RunnerRole::Confinement::USER

  # GitHub's Actions API as the verbs read and write it, with state:
  # runners by scope and name, an org's runner groups — the ai-flow group
  # as the fleet made it, pinned to ai-flow's workflow at v2 and selecting
  # no repo yet (dev#1218: a role pins nothing; the group is its owner's)
  # — which group each runner sits in, each group's selected repositories,
  # and the repos themselves (private, with a derived id). Every write is
  # recorded in order; `enroll!` is config.sh's side of a registration.
  class FakeGitHub
    attr_reader :writes

    AI_FLOW_GROUP_ID = 7

    def initialize
      @runners = {}
      @groups = {
        [ORG, "ai-flow"] => Dev::RunnerRegistry::Group.new(
          id: AI_FLOW_GROUP_ID, name: "ai-flow", visibility: "selected", allows_public_repositories: false,
          restricted_to_workflows: true, selected_workflows: AI_FLOW_PINS,
        ),
      }
      @placements = {}
      @selections = Hash.new { |hash, key| hash[key] = [] }
      @repositories = {}
      @writes = []
      @next_runner_id = 100
      @next_group_id = AI_FLOW_GROUP_ID
    end

    def find(scope:, name:)
      @runners[[scope, name]]
    end

    def amend!(scope:, runner_id:, labels:)
      @writes << [:amend, scope, runner_id, labels]
      key, runner = @runners.find { |(at, _name), candidate| at == scope && candidate.id == runner_id }
      @runners[key] = Dev::RunnerRegistry::Runner.new(id: runner.id, custom_labels: labels, status: runner.status)
    end

    def group(org:, name:)
      @groups[[org, name]] || (name == "Default" ? default_group : nil)
    end

    def create_group!(org:, name:, visibility:, allows_public_repositories:, selected_workflows:)
      @writes << [:create_group, org, name, visibility, selected_workflows]
      @groups[[org, name]] = Dev::RunnerRegistry::Group.new(
        id: (@next_group_id += 1), name: name, visibility: visibility, allows_public_repositories: allows_public_repositories,
        restricted_to_workflows: !selected_workflows.empty?, selected_workflows: selected_workflows,
      )
    end

    def update_group!(org:, group_id:, selected_workflows:, visibility: nil, allows_public_repositories: nil)
      @writes << [:update_group, org, group_id, visibility, allows_public_repositories, selected_workflows]
      key, before = @groups.find { |(at, _name), candidate| at == org && candidate.id == group_id }
      @groups[key] = Dev::RunnerRegistry::Group.new(
        id: group_id, name: before.name, visibility: visibility || before.visibility,
        allows_public_repositories: allows_public_repositories.nil? ? before.allows_public_repositories : allows_public_repositories,
        restricted_to_workflows: !selected_workflows.empty?, selected_workflows: selected_workflows,
      )
    end

    def group_of(org:, runner_id:)
      @placements[[org, runner_id]]
    end

    def runner_groups(org:)
      @placements.select { |(at, _id), _group| at == org }.to_h { |(_at, id), group| [id, group] }
    end

    def group_repositories(org:, group_id:)
      @selections[[org, group_id]]
    end

    def select_group_repositories!(org:, group_id:, repository_ids:)
      @writes << [:select, org, group_id, repository_ids]
      @selections[[org, group_id]] = repository_ids.map do |id|
        repository = @repositories.values.find { |candidate| candidate.id == id }
        Dev::RunnerRegistry::GroupRepository.new(id: id, full_name: repository.full_name)
      end
    end

    def place_in_group!(org:, group_id:, runner_id:)
      @writes << [:place, org, group_id, runner_id]
      @placements[[org, runner_id]] = @groups.values.find { |group| group.id == group_id }
    end

    def repository(repo)
      @repositories[repo] ||= Dev::RunnerRegistry::Repository.new(id: repo.sum, full_name: repo, visibility: "private")
    end

    # A repo made public, as its settings page would.
    def publish!(repo)
      @repositories[repo] = Dev::RunnerRegistry::Repository.new(id: repo.sum, full_name: repo, visibility: "public")
    end

    # config.sh's registration: a runner at the scope, online, carrying the
    # labels, placed in the named group at an org.
    #
    # @return [Dev::RunnerRegistry::Runner]
    def enroll!(scope:, name:, labels:, group:)
      runner = Dev::RunnerRegistry::Runner.new(id: (@next_runner_id += 1), custom_labels: labels, status: "online")
      @runners[[scope, name]] = runner
      @placements[[scope, runner.id]] = self.group(org: scope, name: group) if group
      runner
    end

    # The full names a group selects, as its settings page lists them.
    def selected(org, group_name)
      group = self.group(org: org, name: group_name)
      @selections[[org, group.id]].map(&:full_name)
    end

    # The names registered at a scope.
    def runner_names(scope)
      @runners.keys.select { |at, _name| at == scope }.map(&:last)
    end

    private

    def default_group
      Dev::RunnerRegistry::Group.new(id: 1, name: "Default", visibility: "all", allows_public_repositories: false,
        restricted_to_workflows: false, selected_workflows: [])
    end
  end

  # config.sh and svc.sh, as register drives them: the registration made
  # against the fake GitHub, the slot's `.runner` and `.service` written
  # into its dir. The download and the service install never run.
  class EnrollingSetup < Dev::RunnerSetup
    def initialize(config:, repo:, org:, home:, github:)
      @config = config
      @repo = repo
      @org = org
      @home = home
      @github = github
    end

    def run
      dir = resolve_dir
      FileUtils.mkdir_p(dir)
      scope = resolve_scope
      group = @org ? (@config.group || "Default") : nil
      runner = @github.enroll!(scope: scope, name: resolve_name, labels: @config.labels.split(","), group: group)
      record = { "agentId" => runner.id, "agentName" => resolve_name, "gitHubUrl" => "https://github.com/#{scope}" }
      record["poolName"] = group if group
      File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
      File.write(File.join(dir, ".service"), "actions.runner.#{scope.tr("/", "-")}.#{resolve_name}.service")
    end

    def resolve_dir
      File.expand_path(@config.dir || File.join(@home, "actions-runner-#{@config.role.dir_suffix}"))
    end

    def resolve_name
      @config.name || HOST
    end

    def resolve_scope
      @org ? @repo.split("/").first : @repo
    end
  end

  # The jobs' gh credential on a Mac (JobGhToken): the machine user's
  # token written into the slot's `.env`, nothing asked.
  class WritingJobGhToken < Dev::JobGhToken
    def initialize; end

    def ensure!(runner_dir:)
      path = File.join(runner_dir, ENV_FILE)
      return if File.exist?(path) && File.read(path).include?(KEY)

      File.write(path, "#{KEY}=ghp_machine\n")
    end
  end

  # The retired job-started hook's migration, with no slot carrying one.
  class NoHook < Dev::RetiredJobHook
    def initialize; end

    def remove!(runner_dir:); end
  end

  # The engine step, never reached: no checkout here pins an image.
  class NoEngine < Dev::EngineProvisioner
    def initialize; end

    def provision!(resources:)
      raise "no engine to provision: nothing at hand pins an image"
    end
  end

  # The role address loader's seam: every address names ai-flow's agent,
  # read at the ref asked or at ai-flow's series tag; what it was asked
  # is recorded.
  class AiFlowLoader < Dev::Cli::RoleAddressLoader
    attr_reader :loads

    def initialize
      super()
      @loads = []
    end

    def load(address)
      @loads << address
      raise Dev::Cli::RoleAddressLoader::NotDeclaredError, "#{address} is not declared" unless address.without_ref == AGENT_ADDRESS

      Dev::RunnerRole::AddressedDeclaration.new(address: address, repo: address.repo, ref: address.ref || "v2", version: AI_FLOW_VERSION, declaration: AI_FLOW_AGENT)
    end
  end

  # The host's probes under status, answered from tables: an all-green Mac.
  class CannedExecutor
    def initialize(probe_results: {}, capture_results: {})
      @probe_results = probe_results
      @capture_results = capture_results
    end

    def quiet?(*cmd)
      @probe_results.fetch(cmd, false)
    end

    def capture(*cmd)
      @capture_results.fetch(cmd, "")
    end
  end

  # The sudo session seam status opens for a runner user's facts; a Mac has none.
  class NoSession
    def session!; end
  end

  test "up, then register by address from no checkout: the host converged, two slots enrolled in the org pool the fleet made, each slot's record naming the address and the tag it was read at" do
    Given "a cold Mac and an org whose ai-flow group the fleet made"
    box = build_box

    When "the operator converges the host, then enrolls it in ai-flow's agent role from ~"
    box.up!
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "2"])

    Then "up converged no identity (no checkout, no slot yet); register converged the confined identity, spawned from the operator, and told it of each slot"
    box.identities == [[AGENT_USER, nil, false]]
    box.identity_events == [[:converge, AGENT_USER], [:after_enroll, AGENT_USER, box.slot_dir(1), 1], [:after_enroll, AGENT_USER, box.slot_dir(2), 2]]
    # GitHub holds the pool as the fleet pinned it — register wrote nothing
    # to the group but its selection: two online slots in it, ai-flow alone selected.
    box.github.writes.first == [:select, ORG, FakeGitHub::AI_FLOW_GROUP_ID, [AI_FLOW.sum]]
    box.github.writes.none? { |write| write.first == :create_group || write.first == :update_group }
    box.github.group(org: ORG, name: "ai-flow").selected_workflows == AI_FLOW_PINS
    box.github.runner_names(ORG) == ["#{HOST}-agent", "#{HOST}-agent-2"]
    box.github.runner_groups(org: ORG).values.map(&:name).uniq == ["ai-flow"]
    box.github.selected(ORG, "ai-flow") == [AI_FLOW]
    # Each slot keeps its record — the address, the ref read, the version
    # there, the confined identity, no checkout — and the jobs' credential
    # in its .env.
    box.records.map(&:role_address).uniq == [AGENT_ADDRESS]
    box.records.map(&:role_ref).uniq == ["v2"]
    box.records.map(&:role_version).uniq == [AI_FLOW_VERSION]
    box.records.map(&:confined_as).uniq == [AGENT_USER]
    box.records.map(&:checkout).uniq == [nil]
    box.records.map(&:org).uniq == [true]
    (1..2).all? { |slot| File.read(File.join(box.slot_dir(slot), Dev::JobGhToken::ENV_FILE)).include?("#{Dev::JobGhToken::KEY}=") }
    # The declaration was read once at the address; register said nothing of --org.
    box.loader.loads == [AGENT_ADDRESS]
    box.ui.rows.none? { |_kind, text, _depth| text.include?("--org") }

    Cleanup
    box.remove!
  end

  test "re-running register by address is the no-op: the slots found by their labels, nothing enrolled or written again" do
    Given "a host enrolled in the agent role"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "2"])
    writes_before = box.github.writes.length

    When "register runs again without --slots"
    box.register!(["--role", "#{AI_FLOW}:agent"])

    Then "GitHub was not written; the two slots stand, each said to serve already"
    box.github.writes.length == writes_before
    box.github.runner_names(ORG) == ["#{HOST}-agent", "#{HOST}-agent-2"]
    box.ui.rows.count { |_kind, text, _depth| text.include?("already serves #{ORG}") } == 2

    Cleanup
    box.remove!
  end

  test "grant from no checkout admits the adopter to the pool; status from the adopter's checkout reads granted, the family green, and the footer reaching the role" do
    Given "a host enrolled in the agent role, the adopter not yet admitted"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "2"])
    adopter = box.adopter_checkout

    When "the operator grants the adopter from ~, then status runs in the adopter's checkout"
    box.grant!([ADOPTER, "--role", "#{AI_FLOW}:agent"])
    status_ui = box.status!(adopter)

    Then "the group selects both repos, written whole"
    box.github.selected(ORG, "ai-flow") == [AI_FLOW, ADOPTER]
    box.github.writes.last == [:select, ORG, box.github.group(org: ORG, name: "ai-flow").id, [AI_FLOW.sum, ADOPTER.sum]]
    # Status holds the family against ai-flow's contract at v2 — through
    # the adopter's reference and the slots' records alike — and reads the
    # three facts green: the host, the slots, the grant.
    rows = status_ui.rows
    rows.first == [:frame, "host: #{HOST} — joined to no fleet · os: darwin · service: launchd", 0]
    family = rows.drop_while { |row| row != [:frame, "#{ORG}:ai-flow:agent · slots: 2", 0] }
    family.take(7) == [
      [:frame, "#{ORG}:ai-flow:agent · slots: 2", 0],
      [:note, "  scope: org #{ORG} · group: ai-flow · role: agent · from: #{AI_FLOW}:agent@v2 — " \
              "registered at #{AI_FLOW_VERSION}, series now #{AI_FLOW_VERSION}, declaration unchanged · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from #{AI_FLOW}, {{bold:#{ADOPTER}}}", 1],
      [:note, "#{" " * 9}via #{AI_FLOW}/ai-commands.yml@v2 only", 1],
      [:note, "#{" " * 9}runs-on #{AGENT_LABELS.join(" | ")}", 1],
      [:note, "{{v}} granted: {{bold:#{ADOPTER}}} is selected into group `ai-flow`", 1],
      [:note, "{{v}} slots 1–2: #{HOST}-agent[-<n>] · ~/actions-runner-agent[-<n>] — online · service installed · runs as #{ME} · _work shared with group dev", 1],
    ]
    rows.include?([:note, "this checkout (#{ADOPTER}) reaches: agent", 0])
    rows.last.fetch(1).end_with?("· 0 drifted")
    rows.none? { |_kind, text, _depth| text.include?("{{x}}") || text.include?("from the checkout") }

    Cleanup
    box.remove!
  end

  test "before the grant, status from the adopter's checkout names grant as the one remedy; after a revoke it does again" do
    Given "a host enrolled in the agent role"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "1"])
    adopter = box.adopter_checkout
    not_granted = "{{x}} not granted: #{ADOPTER} is not selected into group `ai-flow` — `dev runner grant #{ADOPTER} --role #{AI_FLOW}:agent` admits it"
    footer = "this checkout (#{ADOPTER}) reaches no family — not agent (`dev runner grant #{ADOPTER} --role #{AI_FLOW}:agent` admits it)"

    When "status runs before the grant, then after a grant and its revoke"
    before = box.status!(adopter).rows
    box.grant!([ADOPTER, "--role", "#{AI_FLOW}:agent"])
    box.grant!([ADOPTER, "--role", "#{AI_FLOW}:agent", "--revoke"])
    after = box.status!(adopter).rows

    Then
    before.include?([:note, not_granted, 1])
    before.include?([:note, footer, 0])
    after.include?([:note, not_granted, 1])
    after.include?([:note, footer, 0])
    box.github.selected(ORG, "ai-flow") == [AI_FLOW]

    Cleanup
    box.remove!
  end

  test "register --role agent from a public adopter's checkout is refused naming the grant by address: a public repo reaches the role through the pinned pool alone" do
    Given "a host enrolled in the agent role; the adopter public, its checkout referencing the role"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "1"])
    box.github.publish!(ADOPTER)
    adopter = box.adopter_checkout
    writes_before = box.github.writes.length

    When "the adopter tries a lane of its own"
    box.register!(["--role", "agent"], checkout: adopter)

    Then "the refusal names the grant, from anywhere; nothing enrolled at the repo, nothing written"
    error = raises Dev::Cli::Builtins::RunnerRegisterCommand::PublicLaneError
    error.message.include?("#{ADOPTER} is public")
    error.message.include?("`dev runner grant #{ADOPTER} --role #{AI_FLOW}:agent`")
    box.github.runner_names(ADOPTER) == []
    box.github.writes.length == writes_before

    Cleanup
    box.remove!
  end

  test "bare grant from the adopter's checkout reads the pool from its one reference and the repo from the checkout" do
    Given "a host enrolled in the agent role; the adopter's checkout references it"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "1"])
    adopter = box.adopter_checkout

    When
    box.grant!([], checkout: adopter)

    Then "the pool the reference names, read at ai-flow's own series tag; the adopter selected"
    box.github.selected(ORG, "ai-flow") == [AI_FLOW, ADOPTER]
    box.loader.loads.last == AGENT_ADDRESS

    Cleanup
    box.remove!
  end

  test "status --check from ~ after register reads the host's posture alone — the identity the records name — and passes on a converged host, GitHub never asked" do
    Given "a host enrolled in the confined agent role"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "1"])
    asked_before = box.loader.loads.length

    When "a job runs the check from no checkout"
    check_ui = box.status!(nil, check: true)

    Then "the host frame carries the identity's facts, every one green; no family frame, no declaration read"
    check_ui.rows.first == [:frame, "host: #{HOST} — joined to no fleet · os: darwin · service: launchd", 0]
    check_ui.rows.include?([:note, "{{v}} job identity #{AGENT_USER} exists", 1])
    check_ui.rows.include?([:note, "{{v}} runner → #{AGENT_USER} sudoers edge (#{ME} → #{AGENT_USER}, NOPASSWD:SETENV)", 1])
    check_ui.rows.none? { |kind, text, _depth| kind == :frame && text.start_with?("agent") }
    check_ui.rows.last.fetch(1).end_with?("· 0 drifted")
    box.loader.loads.length == asked_before

    Cleanup
    box.remove!
  end

  test "up from any directory after register re-converges the identity the slots' records name" do
    Given "a host enrolled in the confined agent role"
    box = build_box
    box.register!(["--role", "#{AI_FLOW}:agent", "--slots", "1"])
    converged_before = box.identity_events.count { |event| event.first == :converge }

    When "up runs from ~"
    box.up!

    Then "the record's identity is converged once more; no slot is told anything"
    box.identity_events.count { |event| event.first == :converge } == converged_before + 1
    box.identity_events.last == [:converge, AGENT_USER]

    Cleanup
    box.remove!
  end

  private

  # A box whose identity double is this test's (typed_mock is Mocha's,
  # and lives in the test).
  def build_box
    Box.new(identity_double: method(:identity_double).to_proc)
  end

  # A job identity recording its admin steps into `events` and making the
  # one slot fact status reads back for real — the `_work` tree. A typed
  # double: JobIdentity is abstract over the platform steps, which the
  # verbs never reach here.
  def identity_double(user, events)
    identity = typed_mock(Dev::JobIdentity)
    identity.define_singleton_method(:converge!) { events << [:converge, user] }
    identity.define_singleton_method(:ensure_engine!) { |**_sizes| raise "no engine for #{user}: nothing pins an image" }
    identity.define_singleton_method(:after_enroll!) do |runner_dir:, slot:|
      FileUtils.mkdir_p(File.join(runner_dir, "_work"))
      events << [:after_enroll, user, runner_dir, slot]
    end
    identity
  end

  # One host against one GitHub: a tmp home for the slot dirs, the fake
  # API, the loader, and the four verbs wired over the same seams — a Mac
  # (no runner user), nothing at hand pinning an image. Every dir the box
  # makes lands under one scratch dir, removed whole by `remove!`.
  class Box
    attr_reader :github, :loader, :ui, :identities, :identity_events, :home

    def initialize(identity_double:)
      @identity_double = identity_double
      @scratch = Dir.mktmpdir("runner-verbs-box-")
      @home = Dir.mktmpdir("home-", @scratch)
      @shared_root = Dir.mktmpdir("data-root-", @scratch)
      @github = FakeGitHub.new
      @loader = AiFlowLoader.new
      @ui = RecordingUi.new
      @identities = []
      @identity_events = []
      @discovery = Dev::RunnerDiscovery.new(home: @home)
    end

    # Remove every dir the box made.
    def remove!
      FileUtils.rm_rf(@scratch)
    end

    # `dev runner up`, from ~.
    def up!
      command = Dev::Cli::Builtins::RunnerUpCommand.new(
        runner_host_factory: method(:runner_host).to_proc,
        runner_user_factory: ->(_ui) { nil },
        role_address_loader: @loader,
        pins_reader: ->(_root) { [] },
      )
      command.call(args: parse(command, []), context: projectless)
    end

    # `dev runner register <argv>`, from ~ unless the adopter's checkout is given.
    def register!(argv, checkout: nil)
      command = Dev::Cli::Builtins::RunnerRegisterCommand.new(
        runner_setup_factory: ->(config, repo, org, _runner_user, _ui) { EnrollingSetup.new(config: config, repo: repo, org: org, home: @home, github: @github) },
        repo_resolver: ->(override) { override || (checkout ? ADOPTER : raise("no checkout to resolve a repo from")) },
        discovery: @discovery,
        registry: @github,
        teardown: Dev::RunnerTeardown.new(executor: nil),
        runner_user_factory: ->(_ui) { nil },
        runner_host_factory: method(:runner_host).to_proc,
        pins_reader: ->(_root) { [] },
        refresher: ->(_scope) { raise "no refresh expected" },
        retired_hook_factory: ->(_runner_user, _ui) { NoHook.new },
        job_token_factory: ->(_ui) { WritingJobGhToken.new },
        role_resolver: Dev::Cli::RoleResolver.new(loader: @loader, lock_reader: ->(root) { lock_of(root) }),
        registration_writer_factory: ->(_runner_user) { Dev::SlotRegistration::Writer.new },
      )
      command.call(args: parse(command, argv), context: checkout ? adopter_context(checkout, ui: @ui) : projectless)
    end

    # `dev runner grant <argv>`, from ~ unless the adopter's checkout is given.
    def grant!(argv, checkout: nil)
      command = Dev::Cli::Builtins::RunnerGrantCommand.new(
        registry: @github,
        refresher: ->(_scope) { raise "no refresh expected" },
        role_resolver: Dev::Cli::RoleResolver.new(loader: @loader, lock_reader: ->(root) { lock_of(root) }),
        repo_resolver: -> { ADOPTER },
      )
      command.call(args: parse(command, argv), context: checkout ? adopter_context(checkout, ui: @ui) : projectless)
    end

    # `dev runner status` in the adopter's checkout (nil: from ~), or
    # `--check`, on a fresh recording Ui, which is returned. The command's
    # default factory is rebuilt with the host's seams injected: gh
    # answers the checkout's repo, the probes an all-green Mac, the
    # identity's facts read through the Darwin adapter.
    def status!(checkout, check: false)
      status_ui = RecordingUi.new
      command = Dev::Cli::Builtins::RunnerStatusCommand.new(
        role_address_loader: @loader,
        runner_status_factory: ->(container_required, project_root, entries, ui) {
          pins = project_root ? lock_of(project_root) : []
          repo = project_root ? ADOPTER : nil
          resolve = ->(reference) { @loader.load(reference.address_for(pins)).bind }
          roles = Dev::Cli::Builtins::RunnerStatusCommand.roles_at_hand(entries, project_root: project_root, repo: repo, resolve: resolve)
          executor = all_green_executor
          Dev::RunnerStatus.new(
            container_required: container_required, pins: pins, repo: repo, roles: roles,
            recorded_roles: Dev::Cli::RecordedRoleLoader.new(role_address_loader: @loader), ui: ui,
            discovery: @discovery, registry: @github, executor: executor, operator: ME, host: HOST, host_os: "darwin",
            host_identity: nil, wsl_runner_host: nil, brewfile_path: nil, steps: NoSession.new,
            reach_factory: ->(_identity) { raise "no runner user to read the lock as" },
            identity_factory: ->(user) { darwin_identity(user, executor) },
            # This host joined no fleet (dev#1208): its records are an empty dir, never this machine's.
            host_records: Dev::Fleet::HostRecord::Store.new(dir: File.join(Dir.mktmpdir("host-records-", @scratch), "fleets")),
          )
        },
      )
      context = checkout ? adopter_context(checkout, ui: status_ui) : Dev::Cli::ExecutionContext.new(ui: status_ui)
      command.call(args: parse(command, check ? ["--check"] : []), context: context)
      status_ui
    end

    # The adopter's checkout, by root: a lock pinning ai-flow at 2.4.1 and
    # a VERSION of its own. Its dev.yml's `runner_roles: agent: { from:
    # d3mlabs/ai-flow }` is the context's (adopter_context).
    def adopter_checkout
      root = Pathname.new(Dir.mktmpdir("adopter-", @scratch))
      root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME).write("0.3.0\n")
      Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([AI_FLOW_PIN]))
      root
    end

    # Slot n's dir, as register names it under the home.
    def slot_dir(slot)
      File.join(@home, "actions-runner-agent#{"-#{slot}" if slot > 1}")
    end

    # Every slot's registration record, in slot order.
    def records
      @discovery.enrollments.sort_by(&:dir).map { |enrollment| Dev::SlotRegistration.read(enrollment.dir) }
    end

    private

    def projectless
      Dev::Cli::ExecutionContext.new(ui: @ui)
    end

    def adopter_context(root, ui:)
      Dev::Cli::ExecutionContext.new(
        ui: ui,
        project: Dev::Cli::ProjectContext.new(name: "homebrew-d3mlabs", root: root, runner_roles: { "agent" => AGENT_REFERENCE }),
      )
    end

    def parse(command, words)
      Dev::Cli::FlagVocabulary.new.parse(command, path: [], args: words)
    end

    def lock_of(root)
      Dev::Deps::LockfileStore.new(dir: Pathname.new(root)).read.pins
    end

    # `dev runner up`'s implementation over this host's seams: no runner
    # user (a Mac), no data root step, no WSL side, no engine, no agent
    # provider configured; the identity's admin steps recorded, its
    # `_work` grant made for real so status reads it back.
    def runner_host(ui)
      Dev::RunnerHost.new(
        ui: ui,
        runner_user_factory: ->(_ui) { nil },
        agent_provider: -> {},
        identity_factory: ->(user, runner_user, _identity_ui, container) {
          @identities << [user, runner_user, container]
          @identity_double.call(user, @identity_events)
        },
        engine_provisioner: NoEngine.new,
        data_root_provisioner: nil,
        wsl_runner_host: nil,
        discovery: @discovery,
        pins_reader: ->(_root) { [] },
        reach_factory: ->(_identity) { raise "no runner user to read the lock as" },
        host_records: Dev::Fleet::HostRecord::Store.new(dir: File.join(Dir.mktmpdir("host-records-", @scratch), "fleets")),
      )
    end

    # The identity's facts as status reads them on a Mac, through the
    # Darwin adapter over the canned probes; no brew, so no lock dir fact.
    def darwin_identity(user, executor)
      Dev::JobIdentity::Darwin.new(
        ui: RecordingUi.new, user: user, runner_user: ME, executor: executor, data_root: @shared_root,
        home_dev: File.join(Dir.mktmpdir("home-dev-", @scratch), "absent"), launch_agents_dir: Dir.mktmpdir("launch-agents-", @scratch),
        brew_executable: nil, owner_of: ->(_path) { ME }, tap: nil,
      )
    end

    # Probes and captures answering an all-green Mac: the identity's user
    # and memberships, the one-way sudoers edge, the shared data root and
    # each slot's `_work` tree cooperative.
    def all_green_executor
      work_trees = @discovery.enrollments.to_h { |enrollment| [["stat", "-f", "%Sg %Sp", File.join(enrollment.dir, "_work")], "dev drwxrwsr-x\n"] }
      CannedExecutor.new(
        probe_results: {
          ["id", "-u", AGENT_USER] => true,
          ["dseditgroup", "-o", "checkmember", "-m", ME, "dev"] => true,
          ["dseditgroup", "-o", "checkmember", "-m", AGENT_USER, "dev"] => true,
          ["sudo", "-n", "-u", AGENT_USER, "true"] => true,
          ["brew", "list", "--formula", "colima"] => true,
        },
        capture_results: work_trees.merge(
          ["stat", "-f", "%Sg %Sp", @shared_root] => "dev drwxrwsr-x\n",
          ["sudo", "-n", "-u", AGENT_USER, "sudo", "-n", "-l"] => "User #{AGENT_USER} may run the following commands on #{HOST}:\n",
        ),
      )
    end
  end
end

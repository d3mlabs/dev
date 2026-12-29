# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/job_identity"
require "dev/job_identity/darwin"
require "dev/job_identity/linux"
require "dev/runner_discovery"
require "dev/runner_group_contract"
require "dev/runner_registry"
require "dev/deps/dependency"
require "dev/host_reach"
require "dev/runner_status"
require "dev/fleet/host_name"
require "dev/fleet/host_record"
require "dev/operator_edge"
require "dev/slot_registration"
require "dev/runner_user"
require "dev/ui"
require "dev/version"
require "dev/wsl_keepalive_task"
require "dev/wsl_runner_host"
require "support/recording_ui"
require "etc"
require "fileutils"
require "date"
require "json"
require "stringio"
require "tmpdir"

# Probe-only executor for status inspection; records nothing mutating (status
# never mutates), answers quiet?/capture from canned tables.
class CannedStatusExecutor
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
end unless defined?(CannedStatusExecutor)

# HostReach's own executor (RunnerSetup::Executor's [out, err, ok] shape):
# answers `gh api <path>` from a set of reachable paths and records every
# argv, so a test sees how the reach probes were run as the runner user.
class RecordingReachExecutor
  attr_reader :calls

  def initialize(reachable:)
    @reachable = reachable
    @calls = []
  end

  def capture(*argv, chdir: nil)
    @calls << argv
    path = argv.fetch(argv.index("api") + 1)
    @reachable.include?(path) ? ["{}", "", true] : ["", "gh: Not Found (HTTP 404)", false]
  end
end unless defined?(RecordingReachExecutor)

# The sudo session seam (Dev::PrivilegedSteps#session!): counts the
# sessions status opened; raises what it was built to, as a declined
# prompt or a headless host would.
class RecordingSteps
  attr_reader :sessions

  def initialize(error: nil)
    @error = error
    @sessions = 0
  end

  def session!
    @sessions += 1
    raise @error if @error
  end
end unless defined?(RecordingSteps)

# The GitHub-side seam for status: answers find from a responder, so tests
# canned-answer labels, absence, or a QueryError (offline); the group a
# runner sits in, the repos a group is visible to, and a repo's visibility
# from tables.
class CannedRegistry
  attr_reader :group_asks

  # The pins ai-flow's roles carry in these tests: its workflows at @main
  # (the declaring checkout at hand, AI_FLOW_ROLES, pins them so).
  PINS = %w[
    d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/heads/main
    d3mlabs/ai-flow/.github/workflows/origin-firing.yml@refs/heads/main
  ].freeze

  class << self
    def group(id:, name:, visibility: "selected", pinned: false)
      Dev::RunnerRegistry::Group.new(id: id, name: name, visibility: visibility, allows_public_repositories: false,
        restricted_to_workflows: pinned, selected_workflows: pinned ? PINS : [])
    end
  end

  DEFAULT_GROUP = group(id: 1, name: "Default")
  AI_FLOW_GROUP = group(id: 7, name: "ai-flow", pinned: true)
  ORCHESTRATOR_GROUP = group(id: 8, name: "ai-orchestrator", visibility: "all", pinned: true)

  # @param group [Dev::RunnerRegistry::Group, nil] the group every runner sits
  #   in unless `groups_by_runner` says otherwise (nil is the anomaly: no
  #   group lists it)
  # @param groups_by_runner [Hash{Integer => Group}] a runner id's group
  # @param repos [Array<String>, Hash{Integer => Array<String>}] the full names a
  #   group is visible to — one list for every group, or one per group id
  # @param public_repos [Array<String>] repos GitHub records as public
  # @param groups [Hash{String => Group}, QueryError] the org's groups by
  #   name, as `group(org:, name:)` finds them (a demanded role's pool,
  #   asked when no family here holds it); a QueryError raises on the ask
  def initialize(group: DEFAULT_GROUP, groups_by_runner: {}, repos: [], public_repos: [], groups: {}, &responder)
    @responder = responder
    @group = group
    @groups_by_runner = groups_by_runner
    @repos = repos
    @public_repos = public_repos
    @groups = groups
    @group_asks = []
  end

  def find(scope:, name:)
    @responder ? @responder.call(scope, name) : nil
  end

  # Every runner's group at the org, as the registry reads it in one pass
  # over the groups: `groups_by_runner`'s, else `group`.
  def runner_groups(org:)
    @group_asks << [org]
    Hash.new(@group).merge(@groups_by_runner)
  end

  def group(org:, name:)
    @group_asks << [org, name]
    raise @groups if @groups.is_a?(Dev::RunnerRegistry::QueryError)

    @groups[name]
  end

  def group_repositories(org:, group_id:)
    names = @repos.is_a?(Hash) ? @repos.fetch(group_id, []) : @repos
    names.each_with_index.map { |name, i| Dev::RunnerRegistry::GroupRepository.new(id: i + 1, full_name: name) }
  end

  def repository(repo)
    visibility = @public_repos.any? { |name| name.casecmp?(repo) } ? "public" : "private"
    Dev::RunnerRegistry::Repository.new(id: 1, full_name: repo, visibility: visibility)
  end
end unless defined?(CannedRegistry)

transform!(RSpock::AST::Transformation)
class Dev::RunnerStatusTest < Minitest::Test
  include SorbetHelper

  # The user this test runs as: it owns every enrollment dir the test
  # writes, so it plays the runner user every slot is expected to run as.
  ME = Etc.getpwuid(Process.uid).name

  # ai-flow's roles as its checkout declares them, bound and at hand — what
  # most tests hold the host's slots against (build_status's default roles)
  # — each carrying its address, the spelling every remedy names.
  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  ORCHESTRATOR_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:orchestrator")
  AGENT = Dev::RunnerRole.declared(
    name: "agent", labels: AGENT_LABELS,
    group: Dev::RunnerGroupContract.new(name: "ai-flow", workflows: CannedRegistry::PINS), confinement: Dev::RunnerRole::Confinement::CONFINED,
    address: AGENT_ADDRESS,
  )
  ORCHESTRATOR = Dev::RunnerRole.declared(
    name: "orchestrator", labels: ["ai-orchestrator"],
    group: Dev::RunnerGroupContract.new(name: "ai-orchestrator", workflows: CannedRegistry::PINS, visibility: Dev::RunnerGroupContract::ALL),
    address: ORCHESTRATOR_ADDRESS,
  )
  AI_FLOW_ROLES = { "agent" => AGENT, "orchestrator" => ORCHESTRATOR }.freeze

  # The register run a family without a record is converged by.
  REGISTER_AGENT = "re-run `dev runner register --role d3mlabs/ai-flow:agent`"
  REGISTER_ORCHESTRATOR = "re-run `dev runner register --role d3mlabs/ai-flow:orchestrator`"
  # The remedy for a pool the org has not got (dev#1218): the group is its
  # owner's to make; register admits the declaring project once it is.
  POOL_UNMADE = "the pool is its owner's to make (the fleet's pools file pins it, plans#105), then " \
    "`dev runner register --role d3mlabs/ai-flow:agent` on a host admits d3mlabs/ai-flow"

  ALL_GREEN_PROBES = {
    ["id", "-u", "ai-agent"] => true,
    ["dseditgroup", "-o", "checkmember", "-m", ME, "dev"] => true,
    ["dseditgroup", "-o", "checkmember", "-m", "human", "dev"] => true,
    ["dseditgroup", "-o", "checkmember", "-m", "ai-agent", "dev"] => true,
    ["sudo", "-n", "-u", "ai-agent", "true"] => true,
    ["brew", "list", "--formula", "colima"] => true,
  }.freeze

  # How the agent lists its own rules through the runner → agent edge.
  AGENT_SUDO_LIST = ["sudo", "-n", "-u", "ai-agent", "sudo", "-n", "-l"].freeze

  # The brew a Mac whose prefix is the operator's has; the identity's edge
  # is read from it (its prefix owner answered as the identity's runner
  # user by build_status — "human" in the tests that read the edge).
  HUMAN_BREW = "/opt/homebrew/bin/brew"

  # `sudo -l` as the agent, in sudo 1.9's layout (tags in its order, not ours).
  AGENT_RULES_HEADER = "User ai-agent may run the following commands on mac:\n"

  # The one reason the drop-in grants the agent no brew (dev#569).
  NO_BREW_EDGE_REASON = Dev::JobIdentity::NO_BREW_EDGE.reason

  # The box's brew by realpath — the path a dev#330-era drop-in named.
  LINUXBREW_REALPATH = "/home/linuxbrew/.linuxbrew/Homebrew/bin/brew"

  # Class methods, defined ahead of the tests: Where tables are evaluated
  # in class scope as the file loads.
  class << self
    # `sudo -l` as the agent listing one rule under the header.
    def agent_rule(rule)
      "#{AGENT_RULES_HEADER}    #{rule}\n"
    end

    # The drift line status prints for a brew rule in the agent's own rules.
    def brew_edge_drift(rule)
      "✗ brew edge present — ai-agent may run brew as another user (#{rule}): #{NO_BREW_EDGE_REASON} (run `dev runner up` to retire it)"
    end
  end

  # The PATH the test's host identities run commands on.
  HOST_PATH = "/opt/brew/bin:/usr/bin"

  # The pins as the reach fact spells them.
  PINS_CLAUSE = "d3mlabs/ai-flow/ai-commands.yml@main, d3mlabs/ai-flow/origin-firing.yml@main only"

  # A reach fact's continuation lines sit under this indent.
  INDENT = " " * 9

  # A family's own line after its slot facts sits under the glyph's width.
  FACT_INDENT = "  "

  # --- the shape (plans#52): frames by subject ----------------------------

  test "a host with no enrollments: the host frame, then the note, then the posture" do
    Given
    ui = RecordingUi.new
    status = build_status(ui: ui)

    When
    status.report

    Then
    ui.rows == [
      [:frame, "host: mac1 — joined to no fleet · os: darwin · service: launchd", 0],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
      [:note, "No runners enrolled on this host (`dev runner register --role owner/repo:<name>` enrolls it in a role from any directory; bare `dev runner register` in a checkout, its build host).", 0],
      [:note, "posture: 0 slots · 1 fact · 0 drifted", 0],
    ]
  end

  # --- the fleet's management slot (dev#1208) -------------------------------

  test "a host a fleet named is titled by its record with the hostname beside it, says what it joined, and frames the management slot as the fleet's, run as the operator" do
    Given "a Mac named jpd-mbp by d3mlabs/fleet, its management slot enrolled and online under its two labels"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-fleet-d3mlabs-fleet", scope: "d3mlabs/fleet", name: "jpd-mbp-fleet")
    File.write(File.join(dir, Dev::SlotRegistration::FILE), management_registration.to_json)
    records_dir = Dir.mktmpdir("host-records-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 41, custom_labels: ["fleet", "host-jpd-mbp"], status: "online", name: "jpd-mbp-fleet") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder), host: "Mac", host_records: records)

    When
    status.report

    Then "the host is the fleet's name; the membership is a fact of the host; the family frame names the slot as the management slot"
    ui.rows.take(3) == [
      [:frame, "host: jpd-mbp (hostname Mac) · os: darwin · service: launchd", 0],
      [:note, "{{v}} joined d3mlabs/fleet as jpd-mbp (management slot d3mlabs/fleet:fleet:1, registration 41)", 1],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
    ]
    rows_from(ui, "d3mlabs/fleet:fleet · slots: 1").take(6) == [
      [:frame, "d3mlabs/fleet:fleet · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo d3mlabs/fleet · role: fleet (management slot) · fleet: d3mlabs/fleet · user: #{ME}", 1],
      [:note, "{{v}} reach: jobs from d3mlabs/fleet", 1],
      [:note, "#{INDENT}via any workflow", 1],
      [:note, "#{INDENT}runs-on fleet | host-jpd-mbp", 1],
      [:note, "{{v}} slot 1: jpd-mbp-fleet · ~/actions-runner-fleet-d3mlabs-fleet — online · service installed · runs as #{ME}", 1],
    ]

    Cleanup
    FileUtils.rm_rf([home, records_dir])
  end

  test "a host whose management slot is gone (unregistered) is said to have left the fleet, naming the rejoin" do
    Given "a record for d3mlabs/fleet and no management slot here"
    ui = RecordingUi.new
    records_dir = Dir.mktmpdir("host-records-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    status = build_status(ui: ui, host: "Mac", host_records: records)

    When
    status.report

    Then
    ui.rows.take(2) == [
      [:frame, "host: jpd-mbp (hostname Mac) · os: darwin · service: launchd", 0],
      [:note, "{{x}} left d3mlabs/fleet: no management slot d3mlabs/fleet:fleet:1 here, joined as jpd-mbp (registration 41) — " \
        "`dev runner join d3mlabs/fleet --as jpd-mbp` rejoins", 1],
    ]

    Cleanup
    FileUtils.rm_rf(records_dir)
  end

  test "two fleets naming the host differently title it by each name in its fleet" do
    Given
    ui = RecordingUi.new
    records_dir = Dir.mktmpdir("host-records-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "acme/fleet", name: Dev::Fleet::HostName.new("mac-1"), registration_id: 9, joined_at: Time.utc(2026, 12, 28)))
    status = build_status(ui: ui, host: "Mac", host_records: records)

    When
    status.report

    Then
    ui.rows.first == [:frame, "host: mac-1 in acme/fleet, jpd-mbp in d3mlabs/fleet (hostname Mac) · os: darwin · service: launchd", 0]

    Cleanup
    FileUtils.rm_rf(records_dir)
  end

  test "on a Linux host that joined a fleet, the operator's sudoers edge is a host fact: green read back whole, red when missing or stale — #{what}" do
    Given "a host rule whose user is runner, a record for d3mlabs/fleet, and the edge's drop-in as root reads it"
    ui = RecordingUi.new
    identity = host_identity("runner")
    edge = Dev::OperatorEdge.new(operator: ME, runner_user: "runner", homes: ["/home/#{ME}", identity.home])
    records_dir = Dir.mktmpdir("host-records-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("box"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    executor = CannedStatusExecutor.new(capture_results: { ["sudo", "-n", "cat", Dev::OperatorEdge::PATH] => listing.call(edge) })
    status = build_status(ui: ui, host: "box", host_os: "linux", host_identity: identity, executor: executor, host_records: records, operator_edge: edge)

    When
    status.report

    Then
    ui.rows.include?([:note, line, 1]) == true

    Cleanup
    FileUtils.rm_rf(records_dir)

    Where
    what       | listing                           | line
    "present"  | ->(edge) { edge.content }         | "{{v}} #{ME}'s sudoers edge on dev's root steps (/etc/sudoers.d/dev-fleet-operator)"
    "missing"  | ->(_edge) { "" }                  | "{{x}} #{ME}'s sudoers edge missing or stale (/etc/sudoers.d/dev-fleet-operator) — the fleet's apply cannot run `dev runner up`'s root steps from the management slot's service; `dev runner up` rewrites it"
    "stale"    | ->(edge) { edge.content + "\n# more" } | "{{x}} #{ME}'s sudoers edge missing or stale (/etc/sudoers.d/dev-fleet-operator) — the fleet's apply cannot run `dev runner up`'s root steps from the management slot's service; `dev runner up` rewrites it"
  end

  test "the default operator edge is OperatorEdge over status's operator, the host rule's user, the operator's home and the runner user's" do
    Given "a Linux host that joined a fleet, the edge intercepted where the default factory builds it"
    identity = host_identity("runner")
    edge = typed_mock(Dev::OperatorEdge)
    records_dir = Dir.mktmpdir("host-records-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("box"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    status = build_status(ui: RecordingUi.new, host: "box", host_os: "linux", host_identity: identity, host_records: records)

    When
    status.report

    Then
    1 * Dev::OperatorEdge.new(operator: ME, runner_user: "runner", homes: [Dir.home, identity.home]) >> edge
    1 * edge.probe_argv >> ["sudo", "-n", "cat", Dev::OperatorEdge::PATH]
    1 * edge.converged?(instance_of(String)) >> true

    Cleanup
    FileUtils.rm_rf(records_dir)
  end

  test "frames are subjects — the host, then one per role family in builtin order — and every slot fact folds into one line when the slots agree" do
    Given "an agent family of three and an orchestrator family of two at d3mlabs, every slot online, a build host at a repo"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    %w[box-agent box-agent-2 box-agent-3].each_with_index { |name, i| write_runner(home, "actions-runner-agent#{"-#{i + 1}" if i > 0}", scope: "d3mlabs", name: name) }
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    write_runner(home, "actions-runner-orchestrator-2", scope: "d3mlabs", name: "box-orchestrator-2")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    ids = { "box-agent" => 1, "box-agent-2" => 2, "box-agent-3" => 3, "box-orchestrator" => 11, "box-orchestrator-2" => 12, "box" => 21 }
    labels = { "box-agent" => AGENT_LABELS, "box-agent-2" => AGENT_LABELS, "box-agent-3" => AGENT_LABELS,
               "box-orchestrator" => ["ai-orchestrator"], "box-orchestrator-2" => ["ai-orchestrator"], "box" => ["snappy"] }
    responder = ->(_scope, name) { Dev::RunnerRegistry::Runner.new(id: ids.fetch(name), custom_labels: labels.fetch(name), status: "online") }
    registry = CannedRegistry.new(
      groups_by_runner: {
        1 => CannedRegistry::AI_FLOW_GROUP, 2 => CannedRegistry::AI_FLOW_GROUP, 3 => CannedRegistry::AI_FLOW_GROUP,
        11 => CannedRegistry::ORCHESTRATOR_GROUP, 12 => CannedRegistry::ORCHESTRATOR_GROUP,
      },
      repos: { 7 => ["d3mlabs/dev", "d3mlabs/plans"] }, &responder
    )
    shared_root = Dir.mktmpdir("data-root-")
    captures = cooperative_work_trees(home, "actions-runner-agent", "actions-runner-agent-2", "actions-runner-agent-3")
      .merge(["stat", "-f", "%Sg %Sp", shared_root] => "dev drwxrwsr-x\n")
    executor = CannedStatusExecutor.new(probe_results: ALL_GREEN_PROBES, capture_results: captures)
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, shared_root: shared_root, host: "box", host_os: "linux")

    When
    status.report

    Then "the family frames are siblings of the host frame, each with its reach and one folded slot line"
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 3") == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 3", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from d3mlabs/dev, d3mlabs/plans", 1],
      [:note, "#{INDENT}via #{PINS_CLAUSE}", 1],
      [:note, "#{INDENT}runs-on ai-ask | ai-edit | ai-split | ai-build | ai-learn", 1],
      [:note, "{{v}} slots 1–3: box-agent[-<n>] · ~/actions-runner-agent[-<n>] — online · service installed · runs as #{ME} · _work shared with group dev", 1],
      [:frame, "d3mlabs:ai-orchestrator:orchestrator · slots: 2", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-orchestrator · role: orchestrator · from: d3mlabs/ai-flow:orchestrator · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from every d3mlabs repo", 1],
      [:note, "#{INDENT}via #{PINS_CLAUSE}", 1],
      [:note, "#{INDENT}runs-on ai-orchestrator", 1],
      [:note, "{{v}} slots 1–2: box-orchestrator[-<n>] · ~/actions-runner-orchestrator[-<n>] — online · service installed · runs as #{ME}", 1],
      [:frame, "JPDuchesne/snappy:build-host · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo JPDuchesne/snappy · role: build-host (builtin) · labels: snappy · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from JPDuchesne/snappy", 1],
      [:note, "#{INDENT}via any workflow", 1],
      [:note, "#{INDENT}runs-on snappy", 1],
      [:note, "{{v}} slot 1: box · ~/actions-runner-snappy — online · service installed · runs as #{ME}", 1],
      [:note, "posture: 6 slots · 13 facts · 0 drifted", 0],
    ]

    # the host frame is first, and the org's groups were read once, for every slot
    ui.rows.fetch(0) == [:frame, "host: box — joined to no fleet · os: linux · service: systemd", 0]
    registry.group_asks == [["d3mlabs"]]

    Cleanup
    FileUtils.rm_rf([home, shared_root])
  end

  # `.runner` records the group config.sh registered into; `dev runner
  # register` moves a slot between groups through the API afterwards
  # (RunnerGroups#place!) and the record keeps the old name. The box's
  # ten orchestrator slots read as a thirteen-slot agent family held
  # against the agent's labels (plans#79 step 4, 2026-11-26).
  test "a slot whose record names the group it was registered into is filed under the group GitHub has it in now" do
    Given "an orchestrator slot whose record says ai-flow, sitting in ai-orchestrator on GitHub, beside an agent slot"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator", pool: "ai-flow")
    ids = { "box-agent" => 1, "box-orchestrator" => 11 }
    labels = { "box-agent" => AGENT_LABELS, "box-orchestrator" => ["ai-orchestrator"] }
    responder = ->(_scope, name) { Dev::RunnerRegistry::Runner.new(id: ids.fetch(name), custom_labels: labels.fetch(name), status: "online") }
    registry = CannedRegistry.new(
      groups_by_runner: { 1 => CannedRegistry::AI_FLOW_GROUP, 11 => CannedRegistry::ORCHESTRATOR_GROUP },
      repos: { 7 => ["d3mlabs/dev"] }, &responder
    )
    executor = CannedStatusExecutor.new(probe_results: ALL_GREEN_PROBES, capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, host: "box", host_os: "linux")

    When
    status.report

    Then "two families of one slot each, the orchestrator's green against its own role"
    ui.rows.select { |kind, _text, _depth| kind == :frame }.map { |_kind, text, _depth| text }.drop(1) ==
      ["d3mlabs:ai-flow:agent · slots: 1", "d3mlabs:ai-orchestrator:orchestrator · slots: 1"]
    rows_from(ui, "d3mlabs:ai-orchestrator:orchestrator · slots: 1").take(6) == [
      [:frame, "d3mlabs:ai-orchestrator:orchestrator · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-orchestrator · role: orchestrator · from: d3mlabs/ai-flow:orchestrator · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from every d3mlabs repo", 1],
      [:note, "#{INDENT}via #{PINS_CLAUSE}", 1],
      [:note, "#{INDENT}runs-on ai-orchestrator", 1],
      [:note, "{{v}} slot 1: box-orchestrator · ~/actions-runner-orchestrator — online · service installed · runs as #{ME}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a deviating slot breaks out of the fold as its own ✗ line, its dir beside its name — #{what}" do
    Given "three orchestrator slots, their records naming their group (what keeps a slot GitHub has lost in its family), the second #{what}"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator", pool: "ai-orchestrator")
    write_runner(home, "actions-runner-orchestrator-2", scope: "d3mlabs", name: "box-orchestrator-2", service: service, pool: "ai-orchestrator")
    write_runner(home, "actions-runner-orchestrator-3", scope: "d3mlabs", name: "box-orchestrator-3", pool: "ai-orchestrator")
    responder = lambda do |_scope, name|
      next nil if name == "box-orchestrator-2" && status_word.nil?

      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: name == "box-orchestrator-2" ? labels : ["ai-orchestrator"], status: name == "box-orchestrator-2" ? status_word : "online")
    end
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP, &responder))

    When
    status.report

    Then "the two agreeing slots fold; the deviant names its findings and the remedy — the role's register by address, from any directory (a slot gone from GitHub, its labels with it, is still the role its record's group names)"
    ui.rows.include?([:note, "{{v}} slots 1, 3: box-orchestrator[-<n>] · ~/actions-runner-orchestrator[-<n>] — online · service installed · runs as #{ME}", 1])
    ui.rows.include?([:note, "{{x}} slot 2: box-orchestrator-2 · ~/actions-runner-orchestrator-2 — #{finding} (#{remedy} to repair, or `dev runner unregister d3mlabs:ai-orchestrator:orchestrator:2` to retire it)", 1])

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                        | status_word | labels                     | service | finding                                                                          | remedy
    "offline on GitHub"         | "offline"   | ["ai-orchestrator"]        | true    | "offline on GitHub — the registration is not being run"                          | REGISTER_ORCHESTRATOR
    "gone on GitHub"            | nil         | ["ai-orchestrator"]        | true    | "gone on GitHub — stale enrollment"                                              | REGISTER_ORCHESTRATOR
    "carrying another label"    | "online"    | ["ai-orchestrator", "gpu"] | true    | "labels ai-orchestrator | gpu, not the role's ai-orchestrator"                   | REGISTER_ORCHESTRATOR
    "without its service"       | "online"    | ["ai-orchestrator"]        | false   | "no service installed"                                                           | REGISTER_ORCHESTRATOR
    "offline and serviceless"   | "offline"   | ["ai-orchestrator"]        | false   | "offline on GitHub — the registration is not being run; no service installed" | REGISTER_ORCHESTRATOR
  end

  test "red slots that agree fold into one row naming each slot id's unregister; a family whose every slot is red adds its id's (dev#623)" do
    Given "two orchestrator slots, both offline on GitHub"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    write_runner(home, "actions-runner-orchestrator-2", scope: "d3mlabs", name: "box-orchestrator-2")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "offline") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP, &responder))

    When
    status.report

    Then "one folded ✗ row keyed by the slots' ordinals, each slot's id in the remedy, then the family's retire line naming its id — not a fact of its own"
    rows_from(ui, "d3mlabs:ai-orchestrator:orchestrator · slots: 2").drop(5).take(2) == [
      [:note, "{{x}} slots 1–2: box-orchestrator[-<n>] · ~/actions-runner-orchestrator[-<n>] — offline on GitHub — the registration is not being run " \
              "(#{REGISTER_ORCHESTRATOR} to repair, or `dev runner unregister d3mlabs:ai-orchestrator:orchestrator:1`, `dev runner unregister d3mlabs:ai-orchestrator:orchestrator:2` to retire them)", 1],
      [:note, "#{FACT_INDENT}every slot red — `dev runner unregister d3mlabs:ai-orchestrator:orchestrator` retires the family", 1],
    ]
    ui.rows.last == [:note, "posture: 2 slots · 3 facts · 1 drifted", 0]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a family whose slots GitHub could not be asked about is not red: no retire line" do
    Given "one slot, GitHub unreachable"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    responder = ->(_scope, _name) { raise Dev::RunnerRegistry::QueryError, "network is unreachable" }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder))

    When
    status.report

    Then
    ui.rows.none? { |_kind, text, _depth| text.include?("retires the family") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a run of consecutive slot suffixes collapses to its ends" do
    Given "four orchestrator slots"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    (2..4).each { |n| write_runner(home, "actions-runner-orchestrator-#{n}", scope: "d3mlabs", name: "box-orchestrator-#{n}") }
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP, &responder))

    When
    status.report

    Then
    ui.rows.include?([:frame, "d3mlabs:ai-orchestrator:orchestrator · slots: 4", 0])
    ui.rows.include?([:note, "{{v}} slots 1–4: box-orchestrator[-<n>] · ~/actions-runner-orchestrator[-<n>] — online · service installed · runs as #{ME}", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "under the host rule a slot owned by anyone but the runner user is drift, named with register as the remedy" do
    Given "an enrollment in the operator's home (owned by this test's user) and a runner user named so it cannot be this test's own user"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder), host_identity: host_identity("svc-runner"))

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} slot 1: JPSFF · ~/actions-runner-snappy — runs as #{ME}, not svc-runner (re-run `dev runner register --repo JPDuchesne/snappy` to repair, or `dev runner unregister JPDuchesne/snappy:build-host:1` to retire it)", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an enrollment under the runner user's home, owned by it, is found there and reads ok" do
    Given "the enrollment where the rule puts it (this test's user plays the runner user)"
    ui = RecordingUi.new
    runner_home = Dir.mktmpdir("runner-home-")
    write_runner(runner_home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 9, custom_labels: ["snappy"], status: "online") }
    status = build_status(ui: ui, registry: CannedRegistry.new(&responder), host_identity: host_identity(ME, home: runner_home))

    When
    status.report

    Then
    ui.rows.include?([:note, "{{v}} slot 1: JPSFF · #{runner_home}/actions-runner-snappy — online · service installed · runs as #{ME}", 1])

    Cleanup
    FileUtils.rm_rf(runner_home)
  end

  # --- reach: one fact, three clauses, the mechanism as evidence ----------

  test "an agent family without the pin: the via clause names what the role expects, and the group is the evidence under the ✗" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry.group(id: 7, name: "ai-flow", pinned: false), repos: ["d3mlabs/dev"], &responder)
    status = build_status(ui: ui, home: home, registry: registry, executor: CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent")))

    When
    status.report

    Then
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(6) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} reach: jobs from d3mlabs/dev", 1],
      [:note, "#{INDENT}via any workflow — the agent role expects #{PINS_CLAUSE}", 1],
      [:note, "#{INDENT}runs-on ai-ask | ai-edit | ai-split | ai-build | ai-learn", 1],
      [:note, "#{INDENT}cause: slots sit in org group `ai-flow` (visibility selected, not restricted to workflows) — #{REGISTER_AGENT}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # dev#657: a role is its project's declaration, so a slot whose record
  # names no address, with no declaration at hand, is known by its pool
  # alone — its reach read, not judged; the remedy is a register by the
  # address, which records it.
  test "a family of a role no declaration at hand names is known by its pool: the reach is a ? fact with the clauses as GitHub has them" do
    Given "a slot in a pinned group `ue-farm`, status run with no declaration of such a role"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs", name: "box-ue-farm", pool: "ue-farm")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: %w[ue gpu], status: "online") }
    group = Dev::RunnerRegistry::Group.new(id: 9, name: "ue-farm", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: ["d3mlabs/cellbound-3d/.github/workflows/build.yml@refs/tags/v3"])
    registry = CannedRegistry.new(group: group, repos: ["d3mlabs/cellbound-3d"], &responder)
    status = build_status(ui: ui, home: home, registry: registry, roles: {})

    When
    status.report

    Then "the frame is named for the pool; the reach is unknown, naming the register by address that records the role; the slot facts are the slot's"
    rows_from(ui, "d3mlabs:ue-farm:ue-farm · slots: 1") == [
      [:frame, "d3mlabs:ue-farm:ue-farm · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ue-farm · role: ue-farm · labels: ue,gpu · fleet: none — declared by no fleet", 1],
      [:note, "{{?}} reach: jobs from d3mlabs/cellbound-3d — unverified: no declaration of a role in group `ue-farm` at hand, and the slots' " \
              "records name no role address (re-run `dev runner register --role owner/repo:<name>` with the address of the role declared in group `ue-farm`)", 1],
      [:note, "#{INDENT}via d3mlabs/cellbound-3d/build.yml@v3 only", 1],
      [:note, "#{INDENT}runs-on ue | gpu", 1],
      [:note, "{{v}} slot 1: box-ue-farm · ~/actions-runner-ue-farm — online · service installed · runs as #{ME}", 1],
      [:note, "posture: 1 slot · 3 facts · 0 drifted", 0],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "the same family from the declaring checkout is held against its declaration, pins at the project's series and all" do
    Given "the ue-farm role as cellbound-3d's dev.yml declares it, bound to the repo at v3"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs", name: "box-ue-farm", pool: "ue-farm")
    write_registration(dir, checkout: "/Users/me/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", role: "ue-farm")
    declaration = Dev::RunnerRole::Declaration.new(
      name: "ue-farm", labels: %w[ue gpu], group: "ue-farm", confinement: Dev::RunnerRole::Confinement::CONFINED,
    )
    role = declaration.bind(repo: "d3mlabs/cellbound-3d", version: "3.1.0")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: %w[ue gpu], status: "online") }
    group = Dev::RunnerRegistry::Group.new(id: 9, name: "ue-farm", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: ["d3mlabs/cellbound-3d/.github/workflows/build.yml@refs/tags/v3"])
    registry = CannedRegistry.new(group: group, repos: ["d3mlabs/cellbound-3d"], &responder)
    shared_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "ai-agent"] => true, ["sudo", "-n", "-u", "ai-agent", "true"] => false },
      capture_results: cooperative_work_trees(home, "actions-runner-ue-farm"),
    )
    status = build_status(ui: ui, home: home, registry: registry, roles: { "ue-farm" => role }, executor: executor, shared_root: shared_root)

    When
    status.report

    Then "the reach reads ok against the declaration (the record from before the version was kept reads as unrecorded), and the host frame carries the confined identity's facts"
    rows_from(ui, "d3mlabs:ue-farm:ue-farm · slots: 1").take(6) == [
      [:frame, "d3mlabs:ue-farm:ue-farm · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ue-farm · role: ue-farm · from: d3mlabs/cellbound-3d:ue-farm — " \
              "registered at an unrecorded version, series now 3.1.0, declaration unchanged · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from d3mlabs/cellbound-3d", 1],
      [:note, "#{INDENT}via d3mlabs/cellbound-3d/build.yml@v3 only", 1],
      [:note, "#{INDENT}runs-on ue | gpu", 1],
      [:note, "{{v}} slot 1: box-ue-farm · ~/actions-runner-ue-farm — online · service installed · runs as #{ME} · _work shared with group dev", 1],
    ]
    ui.rows.include?([:note, "{{v}} job identity ai-agent exists", 1])
    ui.rows.include?([:note, "{{x}} runner → ai-agent sudoers edge missing (#{ME} → ai-agent, NOPASSWD:SETENV) — ai-agent's rules cannot be read without it (run `dev runner up`)", 1])

    Cleanup
    FileUtils.rm_rf([home, shared_root])
  end

  # --- a lane in a role referenced from another project (dev#701, plans#95) --

  # A reference at hand reaches status as the declaring project's own role
  # (the CLI binds it at the address the reference aliases), so the roles
  # at hand are AGENT whether the checkout declares or references it. The
  # lane's borrowed shape alone — what register enrolls — carries no
  # address and no group.
  REFERENCED_AGENT = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  ).as_referenced

  test "a repo-scoped lane of a role referenced here is reported under that role, held at repo scope, with its identity's facts" do
    Given "cellbound-3d's agent lane on this host, status run from the referencing checkout"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs/cellbound-3d", name: "box-agent")
    registry = CannedRegistry.new(repos: ["d3mlabs/cellbound-3d"]) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "ai-agent"] => true }, capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: registry, roles: { "agent" => AGENT }, executor: executor, repo: "d3mlabs/cellbound-3d")

    When
    status.report

    Then "the frame is the role's at the repo; the reach is the repo registration's, ok, with no granted line (the lane is the repo's own); the identity's facts are in the host frame"
    rows_from(ui, "d3mlabs/cellbound-3d:agent · slots: 1").take(6) == [
      [:frame, "d3mlabs/cellbound-3d:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo d3mlabs/cellbound-3d · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from {{bold:d3mlabs/cellbound-3d}}", 1],
      [:note, "#{INDENT}via any workflow", 1],
      [:note, "#{INDENT}runs-on #{AGENT_LABELS.join(" | ")}", 1],
      [:note, "{{v}} slot 1: box-agent · ~/actions-runner-agent — online · service installed · runs as #{ME} · _work shared with group dev", 1],
    ]
    ui.rows.include?([:note, "{{v}} job identity ai-agent exists", 1])
    ui.rows.fetch(-2) == [:note, "this checkout (d3mlabs/cellbound-3d) reaches: agent", 0]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a lane whose labels drifted names the register by the role's address with --repo — the lane is that repo's, from any directory" do
    Given "the slot advertising one agent label short"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs/cellbound-3d", name: "box-agent")
    stale = AGENT_LABELS.take(AGENT_LABELS.length - 1)
    registry = CannedRegistry.new(repos: ["d3mlabs/cellbound-3d"]) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: stale, status: "online") }
    status = build_status(ui: ui, home: home, registry: registry, roles: { "agent" => AGENT }, repo: "d3mlabs/cellbound-3d")

    When
    status.report

    Then
    ui.rows.any? { |_kind, text, _depth| text.include?("(re-run `dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/cellbound-3d` to repair, or") }
    ui.rows.none? { |_kind, text, _depth| text.include?("from the checkout") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  # plans#95: a reference is an alias for the role's address, so the
  # declaring project's org family is held against the group contract read
  # there — from the referencing checkout as from any directory (dev#999
  # left it unverified, when the reference carried no contract).
  test "an org family of a role referenced here is held against the declaring project's contract, while the lane beside it is held at repo scope; a repo of another org gets no granted line" do
    Given "ai-flow's agent family at d3mlabs and snappy's agent lane at the repo, both on this host; status run from snappy, whose agent is a reference"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-snappy-agent", scope: "JPDuchesne/snappy", name: "box-agent")
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev", "d3mlabs/ai-flow"]) do |_scope, _name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online")
    end
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent", "actions-runner-snappy-agent"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: { "agent" => AGENT }, repo: "JPDuchesne/snappy")

    When
    status.report

    Then "the org family's reach reads ok against the contract; no granted line, since a d3mlabs group selects d3mlabs repos; the lane reads ok and is what snappy reaches"
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(6) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from d3mlabs/ai-flow, d3mlabs/dev", 1],
      [:note, "#{INDENT}via #{PINS_CLAUSE}", 1],
      [:note, "#{INDENT}runs-on #{AGENT_LABELS.join(" | ")}", 1],
      [:note, "{{v}} slot 1: box-agent · ~/actions-runner-agent — online · service installed · runs as #{ME} · _work shared with group dev", 1],
    ]
    ui.rows.none? { |_kind, text, _depth| text.include?("granted") }
    rows_from(ui, "JPDuchesne/snappy:agent · slots: 1").take(4) == [
      [:frame, "JPDuchesne/snappy:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo JPDuchesne/snappy · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from {{bold:JPDuchesne/snappy}}", 1],
      [:note, "#{INDENT}via any workflow", 1],
    ]
    ui.rows.include?([:note, "this checkout (JPDuchesne/snappy) reaches: agent", 0])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an org family whose role at hand is a lane's borrowed shape alone is unverified: the remedy is a register by the role's address" do
    Given "the agent family at d3mlabs, the role at hand as a reference binds it for a lane — no group, no address"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev"]) do |_scope, _name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online")
    end
    status = build_status(ui: ui, home: home, registry: registry, roles: { "agent" => REFERENCED_AGENT })

    When
    status.report

    Then
    ui.rows.include?([:note, "{{?}} reach: jobs from d3mlabs/dev — unverified: the agent role is at hand as a lane's shape, and an org family is held " \
                             "against the declaring project's declaration, read at its address (re-run `dev runner register --role owner/repo:agent` " \
                             "with the role's address records it)", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("from the checkout") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "the same org family from the declaring checkout is held against its declaration, and the checkout reads granted" do
    Given "the agent family at d3mlabs, status run where ai-flow declares the role"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev", "d3mlabs/ai-flow"]) do |_scope, _name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online")
    end
    status = build_status(ui: ui, home: home, registry: registry, roles: AI_FLOW_ROLES, repo: "d3mlabs/ai-flow")

    When
    status.report

    Then
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(6) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from {{bold:d3mlabs/ai-flow}}, d3mlabs/dev", 1],
      [:note, "#{INDENT}via #{PINS_CLAUSE}", 1],
      [:note, "#{INDENT}runs-on #{AGENT_LABELS.join(" | ")}", 1],
      [:note, "{{v}} granted: {{bold:d3mlabs/ai-flow}} is selected into group `ai-flow`", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- this checkout's access: granted, or `dev runner grant` (plans#95) -----

  test "an org family's frame says whether this checkout is granted its pool — #{what}" do
    Given "a family at d3mlabs in a group selecting dev and plans, status run from #{repo}"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-slot", scope: "d3mlabs", name: "box", pool: group.name)
    registry = CannedRegistry.new(group: group, repos: ["d3mlabs/dev", "d3mlabs/plans"]) do |_scope, _name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: labels, status: "online")
    end
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-slot"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: roles, repo: repo)

    When
    status.report

    Then "the granted line follows the reach, with grant as the remedy — by the role's address when it is declared, by the group's name when known by its pool; the footer names the role as reached or not"
    rows_from(ui, "d3mlabs:#{group.name}:#{frame} · slots: 1").fetch(5) == [:note, granted, 1]
    ui.rows.include?([:note, footer, 0])

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                                  | repo                        | roles                             | labels              | group                              | frame          | granted                                                                                                                                                                 | footer
    "an admitted repo"                    | "d3mlabs/plans"             | { "agent" => AGENT }              | AGENT_LABELS        | CannedRegistry::AI_FLOW_GROUP      | "agent"        | "{{v}} granted: {{bold:d3mlabs/plans}} is selected into group `ai-flow`"                                                                                                | "this checkout (d3mlabs/plans) reaches: agent"
    "a repo not selected, role declared"  | "d3mlabs/homebrew-d3mlabs"  | { "agent" => AGENT }              | AGENT_LABELS        | CannedRegistry::AI_FLOW_GROUP      | "agent"        | "{{x}} not granted: d3mlabs/homebrew-d3mlabs is not selected into group `ai-flow` — `dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent` admits it" | "this checkout (d3mlabs/homebrew-d3mlabs) reaches no family — not agent (`dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent` admits it)"
    "a repo not selected, role pooled"    | "d3mlabs/homebrew-d3mlabs"  | {}                                | AGENT_LABELS        | CannedRegistry::AI_FLOW_GROUP      | "ai-flow"      | "{{x}} not granted: d3mlabs/homebrew-d3mlabs is not selected into group `ai-flow` — `dev runner grant d3mlabs/homebrew-d3mlabs d3mlabs:ai-flow` admits it"               | "{{x}} this checkout (d3mlabs/homebrew-d3mlabs) reaches no family — `dev runner register --repo d3mlabs/homebrew-d3mlabs` enrolls its build host on this host"
    "an open group"                       | "d3mlabs/homebrew-d3mlabs"  | { "orchestrator" => ORCHESTRATOR } | ["ai-orchestrator"] | CannedRegistry::ORCHESTRATOR_GROUP | "orchestrator" | "{{v}} granted: group `ai-orchestrator` is open to every d3mlabs repo, {{bold:d3mlabs/homebrew-d3mlabs}} among them"                                                    | "this checkout (d3mlabs/homebrew-d3mlabs) reaches: orchestrator"
  end

  test "a role this checkout demands that no family here holds is read from its pool at GitHub: admission is a definite fact from any directory — #{what}" do
    Given "no enrollment on this host; a checkout referencing ai-flow's agent (at hand as the declaring project's role), the pool at d3mlabs as GitHub has it"
    ui = RecordingUi.new
    registry = CannedRegistry.new(groups: groups, repos: ["d3mlabs/dev", "d3mlabs/plans"])
    status = build_status(ui: ui, registry: registry, roles: { "agent" => AGENT }, repo: repo)

    When
    status.report

    Then "one line for the role, then the footer, then the posture"
    ui.rows.last(3) == [
      [:note, fact, 0],
      [:note, footer, 0],
      [:note, "posture: 0 slots · 2 facts · #{drifted} drifted", 0],
    ]

    Where
    what                              | repo                       | groups | fact | footer | drifted
    "granted"                         | "d3mlabs/plans"            | { "ai-flow" => CannedRegistry::AI_FLOW_GROUP }     | "{{v}} agent: {{bold:d3mlabs/plans}} is selected into group `ai-flow` at d3mlabs (no slot of it on this host)" | "this checkout (d3mlabs/plans) reaches: agent" | 0
    "not granted"                     | "d3mlabs/homebrew-d3mlabs" | { "ai-flow" => CannedRegistry::AI_FLOW_GROUP }     | "{{x}} agent: d3mlabs/homebrew-d3mlabs is not selected into group `ai-flow` at d3mlabs — `dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent` admits it"     | "this checkout (d3mlabs/homebrew-d3mlabs) reaches no family — not agent (`dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent` admits it)"           | 1
    "the pool open to every repo"     | "d3mlabs/homebrew-d3mlabs" | { "ai-flow" => CannedRegistry::ORCHESTRATOR_GROUP } | "{{v}} agent: group `ai-orchestrator` at d3mlabs is open to every d3mlabs repo, {{bold:d3mlabs/homebrew-d3mlabs}} among them (no slot of it on this host)"                      | "this checkout (d3mlabs/homebrew-d3mlabs) reaches: agent"                                                                                                               | 0
    "the pool not made yet"           | "d3mlabs/homebrew-d3mlabs" | {}                                                | "{{x}} agent: no runner group `ai-flow` at d3mlabs — #{POOL_UNMADE} and `dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent` this checkout" | "this checkout (d3mlabs/homebrew-d3mlabs) reaches no family — not agent (#{POOL_UNMADE} and `dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent` this checkout)" | 1
    "the declaring project, pool unmade" | "d3mlabs/ai-flow"       | {}                                                | "{{x}} agent: no runner group `ai-flow` at d3mlabs — #{POOL_UNMADE}" | "this checkout (d3mlabs/ai-flow) reaches no family — not agent (#{POOL_UNMADE})" | 1
    "a repo of another org" | "JPDuchesne/snappy" | { "ai-flow" => CannedRegistry::AI_FLOW_GROUP } | "{{x}} agent: the pool `ai-flow` is d3mlabs's and JPDuchesne/snappy is not — `dev runner register --role d3mlabs/ai-flow:agent --repo JPDuchesne/snappy` enrolls slots of it" | "this checkout (JPDuchesne/snappy) reaches no family — not agent (`dev runner register --role d3mlabs/ai-flow:agent --repo JPDuchesne/snappy` enrolls slots of it)" | 1
  end

  test "a role this checkout declares without a group has no pool to ask: the repo reaches it through slots of its own alone" do
    Given "a checkout declaring ue-farm (no group), no enrollment on this host"
    ui = RecordingUi.new
    farm = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu]).bind(repo: "d3mlabs/cellbound-3d", version: "3.1.0")
    status = build_status(ui: ui, registry: CannedRegistry.new, roles: { "ue-farm" => farm }, repo: "d3mlabs/cellbound-3d")

    When
    status.report

    Then
    ui.rows.last(3) == [
      [:note, "{{x}} ue-farm: no slot of it on this host — `dev runner register --role d3mlabs/cellbound-3d:ue-farm` enrolls slots of it", 0],
      [:note, "this checkout (d3mlabs/cellbound-3d) reaches no family — not ue-farm (`dev runner register --role d3mlabs/cellbound-3d:ue-farm` enrolls slots of it)", 0],
      [:note, "posture: 0 slots · 2 facts · 1 drifted", 0],
    ]
  end

  test "a demanded role whose pool GitHub cannot answer for is a ? fact, not a drift, and the footer does not name it as missing" do
    Given "a checkout referencing agent, the org's groups unreadable"
    ui = RecordingUi.new
    registry = CannedRegistry.new(groups: Dev::RunnerRegistry::QueryError.new("network is unreachable"))
    status = build_status(ui: ui, registry: registry, roles: { "agent" => AGENT }, repo: "d3mlabs/plans")

    When
    status.report

    Then
    ui.rows.last(3) == [
      [:note, "{{?}} agent: cannot tell whether d3mlabs/plans is granted its pool — network is unreachable", 0],
      [:note, "this checkout (d3mlabs/plans) reaches no family — agent unverified", 0],
      [:note, "posture: 0 slots · 2 facts · 0 drifted", 0],
    ]
  end

  # --- the job-started hook dev 0.9.x left (dev#700) -------------------------

  test "a slot still carrying the retired job-started hook is a finding — the hook's keys in .env or its script — #{what}" do
    Given "two orchestrator slots, the second from dev 0.9.x"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    stale = write_runner(home, "actions-runner-orchestrator-2", scope: "d3mlabs", name: "box-orchestrator-2", env: env)
    File.write(File.join(stale, "dev-job-started.sh"), "#!/usr/bin/env bash\n") if script
    registry = CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report

    Then "the clean slot holds; the stale one names the hook, with register as the remedy"
    ui.rows.include?([:note, "{{v}} slot 1: box-orchestrator · ~/actions-runner-orchestrator — online · service installed · runs as #{ME}", 1])
    ui.rows.include?([:note, "{{x}} slot 2: box-orchestrator-2 · ~/actions-runner-orchestrator-2 — job-started hook left from dev 0.9.x (dev-job-started.sh) — " \
                             "jobs run the checkout's lock, not a head (#{REGISTER_ORCHESTRATOR} to repair, or `dev runner unregister d3mlabs:ai-orchestrator:orchestrator:2` to retire it)", 1])

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what               | env | script
    "both keys"        | "GH_TOKEN=x\nACTIONS_RUNNER_HOOK_JOB_STARTED=/x/dev-job-started.sh\nDEV_STREAM=d3mlabs/ai-flow@gh ~> 1\n" | false
    "the script alone" | "GH_TOKEN=x\n" | true
  end

  test "a slot whose .env holds only the runner's own lines is not a hook finding" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator", env: "LANG=C\nGH_TOKEN=x\n")
    registry = CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report

    Then
    ui.rows.include?([:note, "{{v}} slot 1: box-orchestrator · ~/actions-runner-orchestrator — online · service installed · runs as #{ME}", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the jobs' gh credential on the Mac rule (JobGhToken) -----------------

  test "on the Mac rule a slot whose .env carries no GH_TOKEN is a finding: its jobs cannot read the keychain login — #{what}" do
    Given "two slots, the second without the jobs' credential"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    write_runner(home, "actions-runner-orchestrator-2", scope: "d3mlabs", name: "box-orchestrator-2", env: env)
    registry = CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report

    Then "the carrying slot holds; the bare one names the credential, with register as the remedy"
    ui.rows.include?([:note, "{{v}} slot 1: box-orchestrator · ~/actions-runner-orchestrator — online · service installed · runs as #{ME}", 1])
    ui.rows.include?([:note, "{{x}} slot 2: box-orchestrator-2 · ~/actions-runner-orchestrator-2 — jobs have no gh credential (no GH_TOKEN in .env; " \
                             "the keychain login is unreadable from the service) (#{REGISTER_ORCHESTRATOR} to repair, or `dev runner unregister d3mlabs:ai-orchestrator:orchestrator:2` to retire it)", 1])

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                     | env
    "the runner's own lines" | "LANG=C\n"
    "no .env"                | nil
  end

  test "on the Linux rule the runner user's login is the credential: a slot without GH_TOKEN in .env is not a finding" do
    Given "a Linux host whose runner user owns the slot, its .env the runner's own"
    ui = RecordingUi.new
    runner_home = Dir.mktmpdir("runner-home-")
    write_runner(runner_home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator", env: "LANG=C\n")
    registry = CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(ui: ui, registry: registry, host_identity: host_identity(ME, home: runner_home), host_os: "linux")

    When
    status.report

    Then
    ui.rows.none? { |_kind, text, _depth| text.include?("no gh credential") }

    Cleanup
    FileUtils.rm_rf(runner_home)
  end

  test "an agent family's group drifted to every repo: the from clause names the expected shape" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry.group(id: 7, name: "ai-flow", visibility: "all", pinned: true), &responder)
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} reach: jobs from every d3mlabs repo — the agent role expects a selection", 1])
    ui.rows.include?([:note, "#{INDENT}cause: slots sit in org group `ai-flow` (visibility all, restricted to 2 workflows) — #{REGISTER_AGENT}", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a build host found in an org group that pins workflows (dev#471): the via clause drifts and the group is named as the cause" do
    Given "an org pool of one custom label sitting in Default, which the console pinned"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ue-engine", scope: "d3mlabs", name: "mac1")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ue-engine"], status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry.group(id: 1, name: "Default", pinned: true), repos: ["d3mlabs/cellbound-3d"], &responder)
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report

    Then
    rows_from(ui, "d3mlabs:Default:build-host · slots: 1").take(6) == [
      [:frame, "d3mlabs:Default:build-host · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: Default · role: build-host (builtin) · labels: ue-engine · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} reach: jobs from d3mlabs/cellbound-3d", 1],
      [:note, "#{INDENT}via #{PINS_CLAUSE} — the build-host role expects any workflow", 1],
      [:note, "#{INDENT}runs-on ue-engine", 1],
      [:note, "#{INDENT}cause: slots sit in org group `Default` (visibility selected, restricted to 2 workflows) — re-run `dev runner register --org --labels ue-engine`", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a build host in a human's unpinned org group reaches its selection through any workflow: no drift, no mechanism named under the reach" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ue-engine", scope: "d3mlabs", name: "mac1")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ue-engine"], status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry.group(id: 2, name: "ue-hosted"), repos: ["d3mlabs/cellbound-3d", "d3mlabs/unreal-engine"], &responder)
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report

    Then "the group is the title's fact alone; the reach's lines carry no cause"
    ui.rows.include?([:frame, "d3mlabs:ue-hosted:build-host · slots: 1", 0])
    ui.rows.include?([:note, "{{v}} reach: jobs from d3mlabs/cellbound-3d, d3mlabs/unreal-engine", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("cause:") }
    ui.rows.none? { |kind, text, _depth| kind == :note && text.include?("ue-hosted") && !text.start_with?("#{FACT_INDENT}scope:") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a build host for a public repo: the role refuses, and the ✗ says the repo is exposed" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-dev", scope: "d3mlabs/dev", name: "mac1")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["dev"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(public_repos: ["d3mlabs/dev"], &responder))

    When
    status.report

    Then
    rows_from(ui, "d3mlabs/dev:build-host · slots: 1").take(6) == [
      [:frame, "d3mlabs/dev:build-host · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo d3mlabs/dev · role: build-host (builtin) · labels: dev · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} reach: jobs from d3mlabs/dev", 1],
      [:note, "#{INDENT}via any workflow", 1],
      [:note, "#{INDENT}runs-on dev", 1],
      [:note, "#{INDENT}exposed: d3mlabs/dev is public and its build-host runners would take jobs from any of its workflows — an approved fork PR's YAML could land on this host. Enroll for a private repo, or put the runners in a group pinned to the workflows that may use them (https://github.com/d3mlabs/dev/blob/main/docs/runners.md#scope).", 1],
    ]

    # the mechanism is evidence under the ✗ too; the exposure carries its own advice, so no remedy follows it
    ui.rows.include?([:note, "#{INDENT}cause: reach is fixed by the repo registration at d3mlabs/dev (its own workflows, no pin) — only an org registration in a group can widen or pin it", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an agent family registered at a private repo (cellbound-3d's Mac slot): its reach is that repo through any workflow, and that is the role's expectation at repo scope — ✓" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "mac-agent")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(&responder)
    status = build_status(ui: ui, home: home, registry: registry, executor: CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-cellbound3d")))

    When
    status.report

    Then
    rows_from(ui, "d3mlabs/cellbound-3d:agent · slots: 1").take(5) == [
      [:frame, "d3mlabs/cellbound-3d:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo d3mlabs/cellbound-3d · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{v}} reach: jobs from d3mlabs/cellbound-3d", 1],
      [:note, "#{INDENT}via any workflow", 1],
      [:note, "#{INDENT}runs-on ai-ask | ai-edit | ai-split | ai-build | ai-learn", 1],
    ]
    ui.rows.none? { |_kind, text, _depth| text.include?("cause:") }
    registry.group_asks.empty?

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "every family frame names its scope by kind — the argument `dev runner unregister` takes — and an org family its group, so two families of one role are told apart without reading the from clause (dev#623, dev#1060)" do
    Given "the Mac today: three org agent slots and cellbound-3d's repo-scoped agent slot"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    %w[mac-agent mac-agent-2 mac-agent-3].each_with_index { |name, i| write_runner(home, "actions-runner-agent#{"-#{i + 1}" if i > 0}", scope: "d3mlabs", name: name) }
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "mac")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev"], &responder)
    captures = cooperative_work_trees(home, "actions-runner-agent", "actions-runner-agent-2", "actions-runner-agent-3", "actions-runner-cellbound3d")
    status = build_status(ui: ui, home: home, registry: registry, executor: CannedStatusExecutor.new(capture_results: captures))

    When
    status.report

    Then
    ui.rows.select { |kind, _text, _depth| kind == :frame }.map { |_kind, text, _depth| text }.drop(1) ==
      ["d3mlabs:ai-flow:agent · slots: 3", "d3mlabs/cellbound-3d:agent · slots: 1"]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "with the runner found but its group unqueryable, the reach is unknown — neither glyph — and the slot line still lands" do
    Given "a registry that lists the runner and then fails on the group lookup"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(&responder)
    registry.define_singleton_method(:runner_groups) { |org:| raise Dev::RunnerRegistry::QueryError, "HTTP 502 from api.github.com" }
    status = build_status(ui: ui, home: home, registry: registry, executor: CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent")))

    When
    status.report

    Then
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(4) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{?}} reach: cannot tell — HTTP 502 from api.github.com", 1],
      [:note, "{{v}} slot 1: box-agent · ~/actions-runner-agent — online · service installed · runs as #{ME} · _work shared with group dev", 1],
    ]
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").none? { |_kind, text, _depth| text.include?("{{x}}") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an org slot no group lists has no reach: a ✗ with register as the remedy" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "mac1")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["x"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(group: nil, &responder))

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} reach: none — no org group at d3mlabs lists mac1 (re-run `dev runner register --org --labels x`)", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # dev#657: a slot whose record names a pool no org group lists any more
  # (the group deleted under it) is known by its pool alone; the register
  # that converges it is by the address of the role declared in that pool.
  test "a pooled-role slot no org group lists has no reach: the remedy is a register by the address of the role in the pool" do
    Given "a slot recorded in pool `ue-farm`, no declaration at hand, GitHub listing it in no group"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ue-farm", scope: "d3mlabs", name: "box-ue-farm", pool: "ue-farm")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: %w[ue gpu], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(group: nil, &responder), roles: {})

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} reach: none — no org group at d3mlabs lists box-ue-farm (re-run `dev runner register --role owner/repo:<name>` " \
                             "with the address of the role declared in group `ue-farm`)", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a family GitHub has lost entirely: its role from the pool, no reach, each slot a stale enrollment" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new, executor: executor)

    When
    status.report

    Then
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(5) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} reach: none — GitHub lists no slot of this family (stale enrollments; #{REGISTER_AGENT})", 1],
      [:note, "{{x}} slot 1: box-agent · ~/actions-runner-agent — gone on GitHub — stale enrollment (#{REGISTER_AGENT} to repair, or `dev runner unregister d3mlabs:ai-flow:agent:1` to retire it)", 1],
      [:note, "#{FACT_INDENT}every slot red — `dev runner unregister d3mlabs:ai-flow:agent` retires the family", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the registration record (dev#959) --------------------------------------

  # The register run that enrolled a slot, as `dev runner register` writes it
  # beside the slot's `.runner` (SlotRegistration::FILE). A role's record
  # carries the role's address — the record's repo declaring it, as a
  # declaration read from the checkout's tree records — unless `addressed:
  # false` writes the shape from before dev kept one (dev#1042: drift).
  def write_registration(dir, checkout: "/Users/me/src/plans", repo: "d3mlabs/plans", org: true, role: "agent", repo_given: false,
                         confined_as: "ai-agent", dev_version: Dev::Version.current, addressed: true,
                         role_address: role && addressed ? Dev::RunnerRole::Address::AtRepo.new(repo: repo, name: role) : nil, role_ref: nil, role_version: nil,
                         fleet: nil, generation: nil)
    registration = Dev::SlotRegistration.new(
      checkout: checkout, repo: repo, org: org, role: role, repo_given: repo_given, confined_as: confined_as, dev_version: dev_version,
      role_address: role_address, role_ref: role_ref, role_version: role_version, fleet: fleet, generation: generation,
    )
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
    registration
  end

  test "a slot that keeps its registration record names the register run on every remedy in the address form: the recorded address, from any directory for a pool" do
    Given "a family GitHub has lost, registered `--role agent` at the org from the plans checkout (the record says org: true and keeps the address; the remedy spells the address, no --org, and no checkout)"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(dir)
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new, executor: executor)

    When
    status.report

    Then "the reach line and the slot line both say what to re-run, from anywhere; the record names no version and the role at hand none, neither red"
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(4) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent — " \
              "registered at an unrecorded version, series now unversioned, declaration unchanged · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} reach: none — GitHub lists no slot of this family (stale enrollments; re-run `dev runner register --role d3mlabs/plans:agent` from any directory)", 1],
      [:note, "{{x}} slot 1: box-agent · ~/actions-runner-agent — gone on GitHub — stale enrollment (re-run `dev runner register --role d3mlabs/plans:agent` from any directory to repair, " \
              "or `dev runner unregister d3mlabs:ai-flow:agent:1` to retire it)", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a record another dev wrote says so on each red line, so a posture change in a release reads apart from a host that drifted on its own" do
    Given "a lost family whose record was written by dev 0.9.0"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(dir, dev_version: "0.9.0")
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new, executor: executor)

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} reach: none — GitHub lists no slot of this family (stale enrollments; re-run `dev runner register --role d3mlabs/plans:agent` from any directory; " \
                             "registered under dev 0.9.0 (this is #{Dev::Version.current}))", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a red host fact names `dev runner up`, never the slot's register run: the host is the operator's to converge" do
    Given "the runner user missing, and a slot that remembers being registered `--repo d3mlabs/cellbound-3d` from outside any checkout"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "box")
    write_registration(dir, checkout: nil, repo: "d3mlabs/cellbound-3d", org: false, role: nil, repo_given: true, confined_as: nil)
    runner_user = host_identity("svc-runner")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "svc-runner"] => false })
    status = build_status(ui: ui, home: home, executor: executor, host_identity: runner_user, operator: ME)

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} runner user svc-runner missing (run `dev runner up`)", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a red host fact under a record another dev wrote says so beside `dev runner up`" do
    Given "the runner user missing, and a slot whose record dev 0.9.0 wrote"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "box")
    write_registration(dir, checkout: nil, repo: "d3mlabs/cellbound-3d", org: false, role: nil, repo_given: true, confined_as: nil, dev_version: "0.9.0")
    runner_user = host_identity("svc-runner")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "svc-runner"] => false })
    status = build_status(ui: ui, home: home, executor: executor, host_identity: runner_user, operator: ME)

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} runner user svc-runner missing (run `dev runner up`; registered under dev 0.9.0 (this is #{Dev::Version.current}))", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "--check reads a repo-scoped family's job identity from its record, no declaration at hand: the identity's facts land in the job's log" do
    Given "a repo-scoped agent slot whose record names ai-agent, the roles at hand empty, the edge missing"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "mac-agent")
    write_registration(dir, checkout: "/Users/me/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "agent", confined_as: "ai-agent")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "ai-agent"] => true, ["sudo", "-n", "-u", "ai-agent", "true"] => false })
    registry = CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" }
    status = build_status(out: out, home: home, registry: registry, executor: executor, roles: {})

    When
    error = assert_raises(Dev::RunnerStatus::PostureDriftError) { status.check }

    Then
    out.string.include?("✓ job identity ai-agent exists")
    out.string.include?("✗ runner → ai-agent sudoers edge missing")
    error.message.start_with?("host posture: ")

    Cleanup
    FileUtils.rm_rf(home)
  end

  # plans#95: the declaration says the role is confined; the identity is
  # ai-agent on every host. A record naming another user — written by a
  # register that let the host name it — is the slot's drift, register the
  # remedy; the host frame inspects ai-agent, never the recorded name.
  test "a slot whose record names another confined identity is drift on its line; the host frame inspects ai-agent, not the recorded user" do
    Given "a confined agent family whose slot's record names builder; ai-agent on the host, builder too"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(dir, confined_as: "builder")
    executor = CannedStatusExecutor.new(
      probe_results: {
        ["id", "-u", "ai-agent"] => true, ["sudo", "-n", "-u", "ai-agent", "true"] => true,
        ["id", "-u", "builder"] => true, ["sudo", "-n", "-u", "builder", "true"] => true,
      },
      capture_results: cooperative_work_trees(home, "actions-runner-agent"),
    )
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(ui: ui, home: home, registry: registry, executor: executor)

    When
    status.report

    Then "ai-agent's facts are reported, builder's never; the slot line names the record's user with the recorded run as the remedy"
    ui.rows.include?([:note, "{{v}} job identity ai-agent exists", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("job identity builder") }
    ui.rows.include?([:note, "{{x}} slot 1: box-agent · ~/actions-runner-agent — record names builder as the confined identity, not ai-agent " \
                             "(re-run `dev runner register --role d3mlabs/plans:agent` from any directory to repair, or `dev runner unregister d3mlabs:ai-flow:agent:1` to retire it)", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # The roles a recorded checkout declares, as the status command reads them
  # (RunnerStatus::RecordedRoles): records what it was asked for.
  class RecordedRolesFake
    include Dev::RunnerStatus::RecordedRoles
    attr_reader :asked

    def initialize(roles)
      @roles = roles
      @asked = []
    end

    def roles_of(registration, remote:)
      @asked << [registration, remote]
      @roles
    end
  end

  test "the roles a slot is held against come from its record, wherever status runs — GitHub read under report, not under --check" do
    Given "a slot in group ai-flow registered from the plans checkout; status run with no role at hand, the recorded checkout declaring agent"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registration = write_registration(dir)
    agent = Dev::RunnerRole::Declaration.new(
      name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
    ).bind(repo: "d3mlabs/plans", version: "1.0.0")
    recorded = RecordedRolesFake.new("agent" => agent)
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/plans"]) do |_scope, _name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online")
    end
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: {}, recorded_roles: recorded)

    When "reporting, then checking (ai-agent's facts drift on this bare host; the check's verdict is not the point)"
    status.report
    assert_raises(Dev::RunnerStatus::PostureDriftError) { status.check }

    Then "the family is agent's, not the pool's; the recorded checkout was asked once per run, references only under report"
    ui.rows.include?([:frame, "d3mlabs:ai-flow:agent · slots: 1", 0])
    !ui.rows.include?([:frame, "d3mlabs:ai-flow:ai-flow · slots: 1", 0])
    recorded.asked == [[registration, true], [registration, false]]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # dev#1042: the spelling that knew a role by `--role` as typed and the
  # checkout alone is retired. A role's record naming no address lends no
  # role — its checkout is not read — and the slot is drift, the recorded
  # run its remedy; a build host's record names no role and is not.
  test "a role's record without an address is drift naming the recorded register run; its checkout lends no role and the slot is known by its pool" do
    Given "an org slot in group ai-flow whose record names --role reviewer from the plans checkout and no address; a build host whose record names neither"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-reviewer", scope: "d3mlabs", name: "box-reviewer", pool: "ai-flow")
    write_registration(dir, role: "reviewer", addressed: false)
    build = write_runner(home, "actions-runner-cellbound", scope: "d3mlabs/cellbound-3d", name: "box")
    write_registration(build, checkout: "/Users/me/src/cellbound", repo: "d3mlabs/cellbound-3d", org: false, role: nil, confined_as: nil)
    # The build host's checkout declares no role: were the reviewer slot's
    # checkout read, its roles would be at hand and the family named `reviewer`.
    recorded = RecordedRolesFake.new({})
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/plans"]) do |_scope, name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: name == "box" ? ["plans"] : AGENT_LABELS, status: "online")
    end
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-reviewer"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "the reviewer slot's checkout was never asked — only the build host's record was — and its family is the pool's; " \
         "the slot is red for the missing address, the recorded run its remedy; the build host's slot is not"
    recorded.asked.map { |registration, _remote| registration.role } == [nil]
    ui.rows.include?([:frame, "d3mlabs:ai-flow:ai-flow · slots: 1", 0])
    !ui.rows.include?([:frame, "d3mlabs:ai-flow:reviewer · slots: 1", 0])
    ui.rows.include?([:note, "{{x}} slot 1: box-reviewer · ~/actions-runner-reviewer — record names role reviewer but no address (registered before dev kept one; " \
                             "the slot is held against no declaration) (re-run `dev runner register --role reviewer` from /Users/me/src/plans to repair, " \
                             "or `dev runner unregister d3mlabs:ai-flow:ai-flow:1` to retire it)", 1])
    ui.rows.include?([:note, "{{v}} slot 1: box · ~/actions-runner-cellbound — online · service installed · runs as #{ME}", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # dev#1217: the record `register --role agent --labels …` writes names
  # the builtin and no address — the builtin's shape, not the retired one.
  test "dev's agent family: known by its record whatever the checkout declares, printed as a builtin with GitHub's labels, confined; no address to lack" do
    Given "two agent slots in org group agents, their records the builtin's (one record, read once as a build host's is); no role at hand"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    one = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "agents")
    two = write_runner(home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2", pool: "agents")
    [one, two].each { |dir| write_registration(dir, checkout: nil, repo: "d3mlabs/dev", role: "agent", addressed: false) }
    recorded = RecordedRolesFake.new({})
    registry = CannedRegistry.new(group: CannedRegistry.group(id: 5, name: "agents"), repos: ["d3mlabs/dev"]) do |_scope, _name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-build"], status: "online")
    end
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent", "actions-runner-agent-2"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then
    recorded.asked.map { |registration, _remote| registration.role } == ["agent"]
    ui.rows.include?([:frame, "d3mlabs:agents:agent · slots: 2", 0])
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: agents · role: agent (builtin) · labels: ai-build · fleet: none — declared by no fleet", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("no address") }
    ui.rows.include?([:note, "{{v}} slots 1–2: box-agent[-<n>] · ~/actions-runner-agent[-<n>] — online · service installed · runs as #{ME} · _work shared with group dev", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- declaration drift named with both versions (dev#1069, plans#95) ------

  # ai-flow's agent declaration as its address reads it today: the tag
  # moved to 1.2.6 since the slot was registered at 1.2.4.
  def agent_at(version, labels: AGENT_LABELS)
    Dev::RunnerRole::Declaration.new(
      name: "agent", labels: labels, group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
    ).bind(repo: "d3mlabs/ai-flow", version: version)
  end

  # A slot registered by address against ai-flow at `version`, no checkout.
  def write_addressed_registration(dir, version:)
    write_registration(dir, checkout: nil, repo: "d3mlabs/ai-flow", role: "d3mlabs/ai-flow:agent", role_address: AGENT_ADDRESS, role_ref: "v1", role_version: version)
  end

  # GitHub's side of a slot in ai-flow's group as the v1 series pins it,
  # the slot online with `labels`.
  def ai_flow_v1_registry(labels:)
    group = Dev::RunnerRegistry::Group.new(id: 7, name: "ai-flow", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1"])
    CannedRegistry.new(group: group, repos: ["d3mlabs/plans"]) { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: labels, status: "online") }
  end

  # The family's frame and what follows it, red rows only.
  def red_rows_from(ui, frame_title)
    rows_from(ui, frame_title).select { |_kind, text, _depth| text.include?("{{x}}") }
  end

  test "a slot registered at 1.2.4 whose series tag now reads 1.2.6 with a label added: the from: line names both versions and the label, then the register" do
    Given "the slot's GitHub labels are 1.2.4's (no ai-learn); the declaration read at the address today is 1.2.6's"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registration = write_addressed_registration(dir, version: "1.2.4")
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: ai_flow_v1_registry(labels: AGENT_LABELS - ["ai-learn"]), executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "both versions and the added label on the from: line, the register that catches the slot up; the label facts status already counts — the reach's runs-on clause, the slot's labels — are the red rows, the line itself counts for nothing"
    rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1").take(5) == [
      [:frame, "d3mlabs:ai-flow:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent@v1 — registered at 1.2.4, series now 1.2.6: " \
              "label ai-learn added → re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} reach: jobs from d3mlabs/plans", 1],
      [:note, "#{INDENT}via d3mlabs/ai-flow/ai-commands.yml@v1 only", 1],
      [:note, "#{INDENT}runs-on ai-ask | ai-edit | ai-split | ai-build — the agent role expects ai-ask | ai-edit | ai-split | ai-build | ai-learn", 1],
    ]
    red_rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1") == [
      [:note, "{{x}} reach: jobs from d3mlabs/plans", 1],
      [:note, "{{x}} slot 1: box-agent · ~/actions-runner-agent — labels ai-ask | ai-edit | ai-split | ai-build, not the role's " \
              "ai-ask | ai-edit | ai-split | ai-build | ai-learn (re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory " \
              "to repair, or `dev runner unregister d3mlabs:ai-flow:agent:1` to retire it)", 1],
    ]
    recorded.asked == [[registration, true]]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a slot a fleet holds (its record stamped by `dev runner apply`) says so where from: would go: fleet: <owner/fleet>@<generation>" do
    Given "the record names d3mlabs/fleet at generation 1.4.0"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(dir, checkout: nil, repo: "d3mlabs/ai-flow", role: "d3mlabs/ai-flow:agent", role_address: AGENT_ADDRESS, role_ref: "v1",
      role_version: "1.2.6", fleet: "d3mlabs/fleet", generation: "1.4.0")
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: ai_flow_v1_registry(labels: AGENT_LABELS), executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "the fleet clause in place of from:, no `fleet: none`, and nothing red"
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · fleet: d3mlabs/fleet@1.4.0", 1])
    red_rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1") == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a record naming the fleet but no generation (stamped by hand) reads the generation as unrecorded" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(dir, checkout: nil, repo: "d3mlabs/ai-flow", role: "d3mlabs/ai-flow:agent", role_address: AGENT_ADDRESS, role_ref: "v1",
      role_version: "1.2.6", fleet: "d3mlabs/fleet")
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: ai_flow_v1_registry(labels: AGENT_LABELS), executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · fleet: d3mlabs/fleet@an unrecorded generation", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "on a host a fleet deployed, a family whose record names no fleet is drift naming the fleet and `dev runner apply`" do
    Given "two families: the agent's record stamped by the fleet, a build host's record from a by-hand register"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    agent_dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(agent_dir, checkout: nil, repo: "d3mlabs/ai-flow", role: "d3mlabs/ai-flow:agent", role_address: AGENT_ADDRESS, role_ref: "v1",
      role_version: "1.2.6", fleet: "d3mlabs/fleet", generation: "1.4.0")
    build_dir = write_runner(home, "actions-runner-dev", scope: "d3mlabs/dev", name: "box", pool: "Default")
    write_registration(build_dir, checkout: "/Users/me/src/dev", repo: "d3mlabs/dev", org: false, role: nil, confined_as: nil)
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent", "actions-runner-dev"))
    group = Dev::RunnerRegistry::Group.new(id: 7, name: "ai-flow", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1"])
    registry = CannedRegistry.new(group: group, repos: ["d3mlabs/plans"]) do |_scope, name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: name == "box" ? ["dev"] : AGENT_LABELS, status: "online")
    end
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "the fleet-held family is clean; the by-hand one reads its labels clause with no `fleet: none` and a red line naming the fleet"
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · fleet: d3mlabs/fleet@1.4.0", 1])
    ui.rows.include?([:note, "#{FACT_INDENT}scope: repo d3mlabs/dev · role: build-host (builtin) · labels: dev", 1])
    red_rows_from(ui, "d3mlabs/dev:build-host · slots: 1").include?([:note, "{{x}} declared by no fleet — d3mlabs/fleet deployed this host and its plan does not " \
      "declare d3mlabs/dev:build-host: `dev runner apply <archive>` retires it, or the fleet's pools file gains it", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # dev#1207: a host carries several owners' fleets; a family is held
  # against its own owner's fleet alone.
  test "on a host d3mlabs's fleet deployed, another owner's family naming no fleet is no drift of it: no fleet of that owner deployed here" do
    Given "the agent's record stamped by d3mlabs/fleet; JPDuchesne/snappy's build host from a by-hand register"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    agent_dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(agent_dir, checkout: nil, repo: "d3mlabs/ai-flow", role: "d3mlabs/ai-flow:agent", role_address: AGENT_ADDRESS, role_ref: "v1",
      role_version: "1.2.6", fleet: "d3mlabs/fleet", generation: "1.4.0")
    snappy_dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    write_registration(snappy_dir, checkout: nil, repo: "JPDuchesne/snappy", org: false, role: nil, repo_given: true, confined_as: nil)
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent", "actions-runner-snappy"))
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/plans"]) do |_scope, name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: name == "box" ? ["snappy"] : AGENT_LABELS, status: "online")
    end
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "snappy's family reads `fleet: none` — JPDuchesne's fleet has not deployed here — and nothing red names d3mlabs/fleet"
    ui.rows.include?([:note, "#{FACT_INDENT}scope: repo JPDuchesne/snappy · role: build-host (builtin) · labels: snappy · fleet: none — declared by no fleet", 1])
    red_rows_of(ui, "JPDuchesne/snappy:build-host · slots: 1") == []
    ui.rows.none? { |_kind, text, _depth| text.include?("declared by no fleet —") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "on a host both owners' fleets deployed, a family naming no fleet is drift of its own owner's fleet, named as such" do
    Given "the agent held by d3mlabs/fleet, snappy's build host by JPDuchesne/fleet; a by-hand build host of each owner beside them"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    agent_dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_registration(agent_dir, checkout: nil, repo: "d3mlabs/ai-flow", role: "d3mlabs/ai-flow:agent", role_address: AGENT_ADDRESS, role_ref: "v1",
      role_version: "1.2.6", fleet: "d3mlabs/fleet", generation: "1.4.0")
    snappy_dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    write_registration(snappy_dir, checkout: nil, repo: "JPDuchesne/snappy", org: false, role: nil, repo_given: true, confined_as: nil,
      fleet: "JPDuchesne/fleet", generation: "0.3.0")
    dev_dir = write_runner(home, "actions-runner-dev", scope: "d3mlabs/dev", name: "box-dev")
    write_registration(dev_dir, checkout: nil, repo: "d3mlabs/dev", org: false, role: nil, repo_given: true, confined_as: nil)
    other_dir = write_runner(home, "actions-runner-other", scope: "JPDuchesne/other", name: "box-other")
    write_registration(other_dir, checkout: nil, repo: "JPDuchesne/other", org: false, role: nil, repo_given: true, confined_as: nil)
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent", "actions-runner-snappy", "actions-runner-dev", "actions-runner-other"))
    labels = { "box-agent" => AGENT_LABELS, "box" => ["snappy"], "box-dev" => ["dev"], "box-other" => ["other"] }
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/plans"]) do |_scope, name|
      Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: labels.fetch(name), status: "online")
    end
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "each held family is clean under its fleet; each by-hand one is red under its own owner's fleet, and never the other's"
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · fleet: d3mlabs/fleet@1.4.0", 1])
    ui.rows.include?([:note, "#{FACT_INDENT}scope: repo JPDuchesne/snappy · role: build-host (builtin) · fleet: JPDuchesne/fleet@0.3.0", 1])
    red_rows_of(ui, "JPDuchesne/snappy:build-host · slots: 1") == []
    red_rows_of(ui, "d3mlabs/dev:build-host · slots: 1") == [[:note, "{{x}} declared by no fleet — d3mlabs/fleet deployed this host and its plan does not " \
      "declare d3mlabs/dev:build-host: `dev runner apply <archive>` retires it, or the fleet's pools file gains it", 1]]
    red_rows_of(ui, "JPDuchesne/other:build-host · slots: 1") == [[:note, "{{x}} declared by no fleet — JPDuchesne/fleet deployed this host and its plan does not " \
      "declare JPDuchesne/other:build-host: `dev runner apply <archive>` retires it, or the fleet's pools file gains it", 1]]
    ui.rows.none? { |_kind, text, _depth| text.include?("fleet: none") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "the same slot once register has run — the record at 1.2.6, GitHub carrying the label — reads declaration unchanged" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_addressed_registration(dir, version: "1.2.6")
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: ai_flow_v1_registry(labels: AGENT_LABELS), executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent@v1 — " \
                             "registered at 1.2.6, series now 1.2.6, declaration unchanged · fleet: none — declared by no fleet", 1])
    red_rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1") == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a slot registered at 1.2.4 against a declaration the 1.2.6 release left as it was: the from: line names both versions and says so, nothing red" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_addressed_registration(dir, version: "1.2.4")
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: ai_flow_v1_registry(labels: AGENT_LABELS), executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent@v1 — " \
                             "registered at 1.2.4, series now 1.2.6, declaration unchanged · fleet: none — declared by no fleet", 1])
    red_rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1") == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a record without a role version — written by an earlier dev — reads as registered at an unrecorded version, and is not red for that alone" do
    Given "a record naming the address and the ref, no version (dev#1034's shape)"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_addressed_registration(dir, version: nil)
    recorded = RecordedRolesFake.new("agent" => agent_at("1.2.6"))
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: ai_flow_v1_registry(labels: AGENT_LABELS), executor: executor, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then
    ui.rows.include?([:note, "#{FACT_INDENT}scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent@v1 — " \
                             "registered at an unrecorded version, series now 1.2.6, declaration unchanged · fleet: none — declared by no fleet", 1])
    red_rows_from(ui, "d3mlabs:ai-flow:agent · slots: 1") == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a build host's frame has no from: line and reads no declaration: its record names no address, nothing to hold it against" do
    Given "a build host slot whose record says `--repo d3mlabs/cellbound-3d`; a recorded-roles reader that answers nothing for it"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "box")
    registration = write_registration(dir, checkout: nil, repo: "d3mlabs/cellbound-3d", org: false, role: nil, repo_given: true, confined_as: nil)
    recorded = RecordedRolesFake.new({})
    registry = CannedRegistry.new { |_scope, _name| Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["cellbound-3d"], status: "online") }
    status = build_status(ui: ui, home: home, registry: registry, roles: {}, recorded_roles: recorded)

    When
    status.report

    Then "labels:, not from:; the record carries no address or version for the reader to follow"
    ui.rows.include?([:note, "#{FACT_INDENT}scope: repo d3mlabs/cellbound-3d · role: build-host (builtin) · labels: cellbound-3d · fleet: none — declared by no fleet", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("from:") || text.include?("registered at") }
    recorded.asked == [[registration, true]]
    registration.role_address.nil?
    registration.role_version.nil?

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "--check reads the host alone: a slot registered by address asks GitHub nothing, under a record with or without a version" do
    Given "an addressed record at 1.2.4; a registry and a recorded-roles reader that would notice a remote read"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registration = write_addressed_registration(dir, version: "1.2.4")
    recorded = RecordedRolesFake.new({})
    registry = CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" }
    status = build_status(out: out, home: home, registry: registry, roles: {}, recorded_roles: recorded)

    When "checking (the bare host's identity facts drift; the verdict is not the point)"
    assert_raises(Dev::RunnerStatus::PostureDriftError) { status.check }

    Then "the record was read for the host alone; no frame, no from: line"
    recorded.asked == [[registration, false]]
    !out.string.include?("from:")
    !out.string.include?("registered at")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "with GitHub unreachable every GitHub-side fact is unknown — neither glyph — and the host's own facts still land" do
    Given "a registry that cannot be queried (offline)"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "mac-box")
    responder = ->(_scope, _name) { raise Dev::RunnerRegistry::QueryError, "network is unreachable" }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder))

    When
    status.report

    Then
    rows_from(ui, "d3mlabs/cellbound-3d:build-host · slots: 1").take(4) == [
      [:frame, "d3mlabs/cellbound-3d:build-host · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: repo d3mlabs/cellbound-3d · role: build-host (builtin) · labels: none · fleet: none — declared by no fleet", 1],
      [:note, "{{?}} reach: cannot tell — network is unreachable", 1],
      [:note, "{{?}} slot 1: mac-box · ~/actions-runner-cellbound3d — service installed · runs as #{ME} · GitHub unreachable (network is unreachable)", 1],
    ]
    ui.rows.none? { |_kind, text, _depth| text.include?("{{x}}") }
    ui.rows.last == [:note, "posture: 1 slot · 3 facts · 0 drifted", 0]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the invocation and the posture ----------------------------------------

  test "in a checkout, the invocation line names the families that repo's jobs reach, and the repo is bold in each from clause — #{what}" do
    Given "an agent family visible to dev and plans, an orchestrator family open to every repo, and a repo-scoped build host of snappy"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    ids = { "box-agent" => 1, "box-orchestrator" => 11, "box" => 21 }
    labels = { "box-agent" => AGENT_LABELS, "box-orchestrator" => ["ai-orchestrator"], "box" => ["snappy"] }
    responder = ->(_scope, name) { Dev::RunnerRegistry::Runner.new(id: ids.fetch(name), custom_labels: labels.fetch(name), status: "online") }
    registry = CannedRegistry.new(
      groups_by_runner: { 1 => CannedRegistry::AI_FLOW_GROUP, 11 => CannedRegistry::ORCHESTRATOR_GROUP },
      repos: { 7 => ["d3mlabs/dev", "d3mlabs/plans"] }, &responder
    )
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, repo: repo)

    When
    status.report

    Then "the footer names what the repo reaches; an org family's frame says whether the repo is granted its pool — a repo of another org gets no such line, an org's groups selecting the org's own repos"
    ui.rows.include?([:note, invocation, 0])
    ui.rows.include?([:note, from_clause, 1])
    ui.rows.select { |_kind, text, _depth| text.include?("granted") }.map { |_kind, text, _depth| text } == granted

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                        | repo                   | invocation                                                                                                                                              | from_clause                                                    | granted
    "an admitted org repo"      | "d3mlabs/dev"          | "this checkout (d3mlabs/dev) reaches: agent, orchestrator"                                                                                              | "{{v}} reach: jobs from {{bold:d3mlabs/dev}}, d3mlabs/plans"   | ["{{v}} granted: {{bold:d3mlabs/dev}} is selected into group `ai-flow`", "{{v}} granted: group `ai-orchestrator` is open to every d3mlabs repo, {{bold:d3mlabs/dev}} among them"]
    "an org repo not selected"  | "d3mlabs/cellbound-3d" | "this checkout (d3mlabs/cellbound-3d) reaches: orchestrator — not agent (`dev runner grant d3mlabs/cellbound-3d --role d3mlabs/ai-flow:agent` admits it)" | "{{v}} reach: jobs from d3mlabs/dev, d3mlabs/plans" | ["{{x}} not granted: d3mlabs/cellbound-3d is not selected into group `ai-flow` — `dev runner grant d3mlabs/cellbound-3d --role d3mlabs/ai-flow:agent` admits it", "{{v}} granted: group `ai-orchestrator` is open to every d3mlabs repo, {{bold:d3mlabs/cellbound-3d}} among them"]
    "the build host's own repo" | "JPDuchesne/Snappy"    | "this checkout (JPDuchesne/Snappy) reaches: build-host — not agent (`dev runner register --role d3mlabs/ai-flow:agent --repo JPDuchesne/Snappy` enrolls slots of it), orchestrator (`dev runner register --role d3mlabs/ai-flow:orchestrator --repo JPDuchesne/Snappy` enrolls slots of it)" | "{{v}} reach: jobs from {{bold:JPDuchesne/snappy}}" | []
  end

  test "a checkout demanding no role that no family admits is a ✗ naming how its build host is enrolled, counted in the posture" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["snappy"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder), roles: {}, repo: "d3mlabs/dev")

    When
    status.report

    Then
    ui.rows.last(2) == [
      [:note, "{{x}} this checkout (d3mlabs/dev) reaches no family — `dev runner register --repo d3mlabs/dev` enrolls its build host on this host", 0],
      [:note, "posture: 1 slot · 4 facts · 1 drifted", 0],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "outside a checkout there is no invocation line" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["snappy"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder))

    When
    status.report

    Then
    ui.rows.none? { |_kind, text, _depth| text.include?("this checkout") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the plain tier ---------------------------------------------------------

  test "through a pipe the same facts print plain: glyphs as characters, the reach clauses under their indent, no markup" do
    Given
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    write_runner(home, "actions-runner-orchestrator-2", scope: "d3mlabs", name: "box-orchestrator-2")
    responder = ->(_scope, name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: name == "box-orchestrator" ? "online" : "offline") }
    registry = CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP, &responder)
    status = build_status(out: out, home: home, registry: registry, repo: "d3mlabs/dev")

    When
    status.report

    Then
    out.string == <<~TEXT
      host: mac1 — joined to no fleet · os: darwin · service: launchd
      ✓ no org Brewfile shipped (nothing to check)
      d3mlabs:ai-orchestrator:orchestrator · slots: 2
        scope: org d3mlabs · group: ai-orchestrator · role: orchestrator · from: d3mlabs/ai-flow:orchestrator · fleet: none — declared by no fleet
      ✓ reach: jobs from every d3mlabs repo
               via #{PINS_CLAUSE}
               runs-on ai-orchestrator
      ✓ granted: group `ai-orchestrator` is open to every d3mlabs repo, d3mlabs/dev among them
      ✓ slot 1: box-orchestrator · ~/actions-runner-orchestrator — online · service installed · runs as #{ME}
      ✗ slot 2: box-orchestrator-2 · ~/actions-runner-orchestrator-2 — offline on GitHub — the registration is not being run (#{REGISTER_ORCHESTRATOR} to repair, or `dev runner unregister d3mlabs:ai-orchestrator:orchestrator:2` to retire it)
      ✗ agent: no runner group `ai-flow` at d3mlabs — #{POOL_UNMADE} and `dev runner grant d3mlabs/dev --role d3mlabs/ai-flow:agent` this checkout
      this checkout (d3mlabs/dev) reaches: orchestrator — not agent (#{POOL_UNMADE} and `dev runner grant d3mlabs/dev --role d3mlabs/ai-flow:agent` this checkout)
      posture: 2 slots · 6 facts · 2 drifted
    TEXT
    !out.string.include?("{{")
    !out.string.include?("\e[")

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- orphaned runner dirs (dev#1061) ------------------------------------

  test "a runner dir with binaries and no enrollment that no family names is an orphan: red, sized, with the dir to delete and the --dir that re-enrolls it; a further slot's dir mid-register is not" do
    Given "an agent slot enrolled, its slot 2 downloading (binaries, no .runner yet), and a leftover dir of an older naming generation on the Mac"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "mac1-agent")
    write_download(home, "actions-runner-agent-2")
    leftover = write_download(home, "actions-runner-mac1-ai-ask")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(groups_by_runner: { 1 => CannedRegistry::AI_FLOW_GROUP }, repos: ["d3mlabs/dev"], &responder)
    captures = cooperative_work_trees(home, "actions-runner-agent").merge(["du", "-sk", leftover] => "1363148\t#{leftover}\n")
    executor = CannedStatusExecutor.new(probe_results: ALL_GREEN_PROBES, capture_results: captures)
    status = build_status(ui: ui, home: home, registry: registry, executor: executor)

    When
    status.report

    Then "one red line after the family frames, before the posture; slot 2's dir is named by the family and not listed"
    ui.rows.fetch(-2) == [:note, "{{x}} orphaned runner dir ~/actions-runner-mac1-ai-ask (1.3 GiB): binaries and no enrollment, named by no family — " \
                                 "delete it (`rm -rf #{leftover}`), or `dev runner register --dir #{leftover} …` re-enrolls it in place, its _work kept", 0]
    ui.rows.last.fetch(1).start_with?("posture: 1 slot · ")
    ui.rows.none? { |_kind, text, _depth| text.include?("actions-runner-agent-2") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a leftover under the runner user's home is sized as the runner user and deleted as it — #{what}" do
    Given "a Linux host whose runner user (this test's user, who owns the dirs it writes) holds a leftover in its home; the operator someone else"
    ui = RecordingUi.new
    runner_home = Dir.mktmpdir("runner-home-")
    leftover = write_download(runner_home, "actions-runner-JPSFF-ai-ask")
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", ME] => true, as_runner("true", user: ME) => reachable, as_runner("gh", "auth", "status", user: ME) => true },
      capture_results: {
        as_runner("gh", "api", "user", "--jq", ".login", user: ME) => "d3mlabs-buildhost\n",
        as_runner("gh", "api", "user", "-i", user: ME) => "HTTP/2.0 200 OK\n\n{}",
        as_runner("du", "-sk", leftover, user: ME) => "#{3 * 1024 * 1024}\t#{leftover}\n",
      },
    )
    status = build_status(ui: ui, executor: executor, host_identity: host_identity(ME, home: runner_home), operator: "human", host: "JPSFF", host_os: "linux")

    When
    status.report

    Then "the dir is absolute (another home), the delete runs as its owner, the size is the runner user's answer or unknown"
    ui.rows.include?([:note, "#{glyph} orphaned runner dir #{leftover} (#{size}): binaries and no enrollment, named by no family — " \
                             "delete it (`sudo -u #{ME} rm -rf #{leftover}`), or `dev runner register --dir #{leftover} …` re-enrolls it in place, its _work kept", 0])

    Cleanup
    FileUtils.rm_rf(runner_home)

    Where
    what                                  | reachable | glyph   | size
    "sudo lets the operator ask"          | true      | "{{x}}" | "3.0 GiB"
    "sudo needs a password: size unknown" | false     | "{{?}}" | "size: cannot tell as human"
  end

  test "an orphan holding a file of another owner is deleted as root: the remedy says so, find as the owner having printed a path" do
    Given "a leftover of the operator's with a root-owned file under it (a job's _work on Linux)"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    leftover = write_download(home, "actions-runner-old")
    captures = {
      ["du", "-sk", leftover] => "#{3 * 1024 * 1024}\t#{leftover}\n",
      Dev::RunnerTeardown.foreign_files_argv(leftover, ME) => "#{leftover}/_work/x/.git/objects\n",
    }
    status = build_status(ui: ui, home: home, executor: CannedStatusExecutor.new(capture_results: captures))

    When
    status.report

    Then
    ui.rows.include?([:note, "{{x}} orphaned runner dir ~/actions-runner-old (3.0 GiB): binaries and no enrollment, named by no family — " \
                             "delete it (`sudo rm -rf #{leftover}, files of another owner in it`), or `dev runner register --dir #{leftover} …` re-enrolls it in place, its _work kept", 0])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- selecting by id (dev#1068) ------------------------------------------

  test "a family id selects its frame alone: no host frame, no other family, the posture of what was shown" do
    Given "an agent family and an orchestrator family, status asked for the orchestrator's id"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator", pool: "ai-orchestrator")
    responder = ->(_scope, name) { Dev::RunnerRegistry::Runner.new(id: name == "box-agent" ? 1 : 11, custom_labels: name == "box-agent" ? AGENT_LABELS : ["ai-orchestrator"], status: "online") }
    registry = CannedRegistry.new(groups_by_runner: { 1 => CannedRegistry::AI_FLOW_GROUP, 11 => CannedRegistry::ORCHESTRATOR_GROUP }, &responder)
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report(Dev::RunnerFamily::Id.parse("d3mlabs:ai-orchestrator:orchestrator"))

    Then
    ui.rows.select { |kind, _text, _depth| kind == :frame }.map { |_kind, text, _depth| text } == ["d3mlabs:ai-orchestrator:orchestrator · slots: 1"]
    ui.rows.none? { |_kind, text, _depth| text.include?("box-agent") }
    ui.rows.last == [:note, "posture: 1 slot · 2 facts · 0 drifted", 0]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a slot id titles the frame with the slot's id and shows that slot alone" do
    Given "three agent slots, status asked for slot 2"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2", pool: "ai-flow")
    write_runner(home, "actions-runner-agent-3", scope: "d3mlabs", name: "box-agent-3", pool: "ai-flow")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev"], &responder)
    executor = CannedStatusExecutor.new(capture_results: cooperative_work_trees(home, "actions-runner-agent", "actions-runner-agent-2", "actions-runner-agent-3"))
    status = build_status(ui: ui, home: home, registry: registry, executor: executor)

    When
    status.report(Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow:agent:2"))

    Then
    ui.rows.include?([:frame, "d3mlabs:ai-flow:agent:2", 0])
    ui.rows.include?([:note, "{{v}} slot 2: box-agent-2 · ~/actions-runner-agent-2 — online · service installed · runs as #{ME} · _work shared with group dev", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("slots 1") || text.include?("box-agent-3") }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a group prefix shows the group's own frame — its selection — then every family in the group" do
    Given "an agent family in ai-flow, which selects dev and plans"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev", "d3mlabs/plans"], groups: { "ai-flow" => CannedRegistry::AI_FLOW_GROUP }, &responder)
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report(Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow"))

    Then
    ui.rows.take(2) == [[:frame, "group: d3mlabs:ai-flow", 0], [:note, "{{v}} granted: d3mlabs/dev, d3mlabs/plans", 1]]
    ui.rows.include?([:frame, "d3mlabs:ai-flow:agent · slots: 1", 0])

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a group prefix's frame says what the group is — #{what}" do
    Given "an agent family in ai-flow; the group asked for is #{what}"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, groups: groups, &responder)
    status = build_status(ui: ui, home: home, registry: registry)

    When
    status.report(Dev::RunnerFamily::Id.parse("d3mlabs:#{group}"))

    Then
    ui.rows.take(2) == [[:frame, "group: d3mlabs:#{group}", 0], [:note, fact, 1]]

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                 | group             | groups                                                           | fact
    "unknown at the org" | "nowhere"         | {}                                                               | "{{x}} no runner group `nowhere` at d3mlabs — `dev runner register --role <address>` on a host makes a declared role's"
    "open to every repo" | "ai-orchestrator" | { "ai-orchestrator" => CannedRegistry::ORCHESTRATOR_GROUP }      | "{{v}} open to every d3mlabs repo"
    "selecting no repo"  | "ai-flow"         | { "ai-flow" => CannedRegistry::AI_FLOW_GROUP }                   | "{{x}} selects no repo — `dev runner grant <d3mlabs/repo> d3mlabs:ai-flow` admits one"
    "unreadable"         | "ai-flow"         | Dev::RunnerRegistry::QueryError.new("HTTP 502 from api.github.com") | "{{?}} cannot read group `ai-flow` at d3mlabs — HTTP 502 from api.github.com"
  end

  test "a selector nothing on this host answers to says so, naming the families here" do
    Given "an agent family alone"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, &responder))

    When
    status.report(Dev::RunnerFamily::Id.parse("d3mlabs/dev:build-host"))

    Then
    ui.rows == [[:note, "{{x}} nothing on this host answers to d3mlabs/dev:build-host (this host has d3mlabs:ai-flow:agent)", 0]]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a slot GitHub holds in Default while its role declares ai-flow reads under Default, red: declared elsewhere, the register places it" do
    Given "an agent slot whose record and GitHub both put it in Default"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder))

    When
    status.report

    Then "the id names where the slot is; the drift line where it should be"
    rows_from(ui, "d3mlabs:Default:agent · slots: 1").take(3) == [
      [:frame, "d3mlabs:Default:agent · slots: 1", 0],
      [:note, "#{FACT_INDENT}scope: org d3mlabs · group: Default · role: agent · from: d3mlabs/ai-flow:agent · fleet: none — declared by no fleet", 1],
      [:note, "{{x}} declared in group `ai-flow`, not `Default` — re-run `dev runner register --role d3mlabs/ai-flow:agent` places the slots", 1],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "--check reports no orphan: a dir nothing is enrolled in is no job's posture" do
    Given "a leftover and nothing enrolled"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_download(home, "actions-runner-old")
    status = build_status(ui: ui, home: home)

    When
    status.check

    Then
    ui.rows.none? { |_kind, text, _depth| text.include?("orphaned") }
    ui.rows.last == [:note, "posture: 0 slots · 1 fact · 0 drifted", 0]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the host frame: the host rule --------------------------------------

  test "the host frame carries the runner user's facts: it exists, is logged in to GitHub as someone, and its token's expiry is read — #{what}" do
    Given
    ui = RecordingUi.new
    headers = expires_in.nil? ? "HTTP/2.0 200 OK\n\n{}" : expiring_in(expires_in)
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "runner"] => exists, as_runner("true") => true, as_runner("gh", "auth", "status") => logged_in },
      capture_results: {
        as_runner("gh", "api", "user", "--jq", ".login") => "d3mlabs-buildhost\n",
        as_runner("gh", "api", "user", "-i") => headers,
      },
    )
    status = build_status(ui: ui, executor: executor, host_identity: host_identity("runner"), operator: "human", host: "JPSFF", host_os: "linux")

    When
    status.report

    Then
    ui.rows.fetch(0) == [:frame, "host: JPSFF — joined to no fleet · os: linux · service: systemd", 0]
    ui.rows.include?([:note, expected, 1])

    Where
    what                        | exists | logged_in | expires_in | expected
    "all good, token expires"   | true   | true      | 365        | "{{v}} gh login: d3mlabs-buildhost (token expires #{(Date.today + 365).iso8601})"
    "a token with no expiry"    | true   | true      | nil        | "{{v}} gh login: d3mlabs-buildhost (token does not expire)"
    "a token about to expire"   | true   | true      | 10         | "{{x}} gh login: d3mlabs-buildhost (token expires #{(Date.today + 10).iso8601} — within 30 days; renew it, then `sudo -iu runner gh auth login --with-token`)"
    "no gh login"               | true   | false     | nil        | "{{x}} no gh login — `sudo -iu runner gh auth login --with-token`"
    "no such user"              | false  | false     | nil        | "{{x}} runner user runner missing (run `dev runner up`)"
  end

  # dev#1001: a job runs status as the runner user, with the App's GH_TOKEN
  # in its environment. The login went through `sudo -n` regardless (the
  # runner user has no rule for itself: "no gh login" on every reply),
  # and bare it would have read the job's token, not the stored login.
  test "as the runner user (a job) the gh login is probed bare, without the job's token in the environment" do
    Given "status run by the runner user, whose stored login answers only when the job's token is out of the way"
    ui = RecordingUi.new
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "runner"] => true, without_job_token("gh", "auth", "status") => true },
      capture_results: {
        without_job_token("gh", "api", "user", "--jq", ".login") => "d3mlabs-buildhost\n",
        without_job_token("gh", "api", "user", "-i") => "HTTP/2.0 200 OK\n\n{}",
      },
    )
    status = build_status(ui: ui, executor: executor, host_identity: host_identity("runner"), operator: "runner", host: "JPSFF", host_os: "linux")

    When
    status.report

    Then "the stored login is the fact, as from a login shell"
    ui.rows.include?([:note, "{{v}} gh login: d3mlabs-buildhost (token does not expire)", 1])
    ui.rows.none? { |row| row[1].to_s.include?("no gh login") }
  end

  # dev#348: a sudo the operator cannot pass without a prompt used to read
  # as "no gh login" — a red line whose remedy would overwrite a working
  # login. Status never prompts; what it cannot ask as the runner user it
  # reports as unknown, with the command that can.
  test "when the operator cannot run as the runner user without a prompt, the gh login is unknown — not absent — and nothing downstream is probed" do
    Given "a runner user sudo -n refuses the operator for, and a lock to check reach over"
    out = StringIO.new
    pins = [Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "1", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })]
    reach = typed_mock(Dev::HostReach)
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "runner"] => true, as_runner("true") => false, as_runner("gh", "auth", "status") => false })
    status = build_status(out: out, executor: executor, host_identity: host_identity("runner"), pins: pins, reach: reach, operator: "human")

    When
    status.report

    Then "one ? line naming who could not tell and how to find out; no ✗, no login remedy, no reach lines"
    0 * reach.check
    out.string.include?("? gh login: cannot tell as human (sudo as runner needs a password here) — check with `sudo -iu runner gh auth status`")
    !out.string.include?("no gh login")
    !out.string.include?("✗ ")
    !out.string.include?("can read")
  end

  # dev#966: the edge the drop-in grants is runner → identity. Probed as
  # the operator it read the operator's own (absent) rule — red without a
  # cached root credential, green with one. It is probed as the runner
  # user, the way a job exercises it, and so are the identity's rules.
  test "on the Linux rule the runner → identity edge and the identity's rules are probed as the runner user — #{what}" do
    Given "an org agent slot, the agent user, and a host whose edge probe as the runner user answers #{edge}"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    data_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(
      probe_results: {
        ["id", "-u", "runner"] => true, ["id", "-u", "ai-agent"] => true, as_runner("true") => true,
        as_runner("sudo", "-n", "-u", "ai-agent", "true") => edge,
      },
      capture_results: {
        ["id", "-nG", "runner"] => "runner dev\n", ["id", "-nG", "ai-agent"] => "ai-agent dev\n",
        ["stat", "-c", "%G %A", data_root] => "dev drwxrwsr-x\n",
        as_runner(*AGENT_SUDO_LIST) => self.class.agent_rule("(runner) SETENV: NOPASSWD: #{LINUXBREW_REALPATH}"),
      },
    )
    identity = Dev::JobIdentity::Linux.new(
      ui: RecordingUi.new, user: "ai-agent", runner_user: "runner", executor: executor, data_root: data_root, tap: nil, brew_executable: nil,
      owner_of: ->(_path) { "runner" },
    )
    status = build_status(out: out, home: home, registry: CannedRegistry.new { |_s, _n| nil }, executor: executor, identity: identity,
      host_identity: host_identity("runner"), operator: "human", host_os: "linux")

    When
    status.report

    Then "the edge fact is the runner user's probe, and the rules behind it are read the same way"
    out.string.include?(expected_edge)
    out.string.include?("brew edge present") == edge
    !out.string.include?("✗ runner → ai-agent sudoers edge missing") || !edge

    Cleanup
    FileUtils.rm_rf([home, data_root])

    Where
    what                | edge  | expected_edge
    "the edge in place" | true  | "✓ runner → ai-agent sudoers edge (runner → ai-agent, NOPASSWD:SETENV)"
    "the edge missing"  | false | "✗ runner → ai-agent sudoers edge missing (runner → ai-agent, NOPASSWD:SETENV)"
  end

  test "when the operator cannot run as the runner user without a prompt, the edge is unknown — not missing — and the identity's rules are not read" do
    Given "an org agent slot and a runner user sudo -n refuses the operator for"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    data_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "runner"] => true, ["id", "-u", "ai-agent"] => true, as_runner("true") => false })
    identity = Dev::JobIdentity::Linux.new(
      ui: RecordingUi.new, user: "ai-agent", runner_user: "runner", executor: executor, data_root: data_root, tap: nil, brew_executable: nil,
      owner_of: ->(_path) { "runner" },
    )
    status = build_status(out: out, home: home, registry: CannedRegistry.new { |_s, _n| nil }, executor: executor, identity: identity,
      host_identity: host_identity("runner"), operator: "human", host_os: "linux")

    When
    status.report

    Then
    out.string.include?("? runner → ai-agent sudoers edge: cannot tell as human (sudo as runner needs a password here) — check with `sudo -iu runner sudo -n -u ai-agent true`")
    !out.string.include?("sudoers edge missing")
    !out.string.include?("brew edge")

    Cleanup
    FileUtils.rm_rf([home, data_root])
  end

  test "status opens one sudo session before the host frame when the runner user is not the operator — the report, never --check, never when the operator is the runner user — #{what}" do
    Given "a Linux host rule whose runner user is #{runner}, status run by #{operator}"
    steps = RecordingSteps.new
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", runner] => true })
    status = build_status(out: StringIO.new, executor: executor, host_identity: host_identity(runner), operator: operator, host_os: "linux",
      registry: CannedRegistry.new { |_s, _n| nil }, steps: steps)

    When
    verb == :report ? status.report : status.check

    Then
    steps.sessions == sessions

    Where
    what                                   | runner   | operator | verb    | sessions
    "the report, as the operator"          | "runner" | "human"  | :report | 1
    "--check, as the operator"             | "runner" | "human"  | :check  | 0
    "the report, as the runner user (job)" | "runner" | "runner" | :report | 0
  end

  test "a declined or impossible sudo session leaves the report to its -n probes: the runner user's facts read unknown, nothing raises" do
    Given "a session that cannot open"
    out = StringIO.new
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "runner"] => true })
    status = build_status(out: out, executor: executor, host_identity: host_identity("runner"), operator: "human", host_os: "linux",
      registry: CannedRegistry.new { |_s, _n| nil }, steps: RecordingSteps.new(error: Dev::PrivilegedSteps::StepFailedError.new("declined")))

    When
    status.report

    Then
    out.string.include?("? gh login: cannot tell as human (sudo as runner needs a password here)")
  end

  # dev#337: jobs upgrade dev through brew, so the prefix must be the
  # runner user's; status says whose it is.
  test "the host frame reports who owns the toolchain: the runner user, or drift with the chown" do
    Given "a logged-in runner user, and a Linuxbrew prefix owned by #{owner}"
    out = StringIO.new
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "runner"] => true, as_runner("true") => true, as_runner("gh", "auth", "status") => true },
      capture_results: { as_runner("gh", "api", "user", "--jq", ".login") => "d3mlabs-buildhost\n" },
    )
    identity = host_identity("runner", brew: "/home/linuxbrew/.linuxbrew/bin/brew", owner_of: ->(_path) { owner })
    status = build_status(out: out, executor: executor, host_identity: identity, operator: "human")

    When
    status.report

    Then
    out.string.include?(expected)

    Where
    owner        | expected
    "runner"     | "✓ toolchain: /home/linuxbrew/.linuxbrew owned by runner"
    "jpduchesne" | "✗ toolchain: /home/linuxbrew/.linuxbrew owned by jpduchesne, not runner — jobs cannot upgrade dev (run `dev runner up`)"
  end

  test "a host without brew has no toolchain line" do
    Given
    out = StringIO.new
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "runner"] => true })
    status = build_status(out: out, executor: executor, host_identity: host_identity("runner"))

    When
    status.report

    Then
    !out.string.include?("toolchain:")
  end

  test "with a checkout's lock, the host frame says what the runner user can and cannot read of it — the grant on each miss" do
    Given "two targets, one unreachable"
    ui = RecordingUi.new
    pins = [
      Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "1", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" }),
      Dev::Deps::Dependency.new(name: "x-linux", integration: :image, group: :app, version: "1", hash: nil,
        metadata: { "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "registry" => "ghcr.io/d3mlabs" }),
    ]
    reach = typed_mock(Dev::HostReach)
    target = Dev::HostReach.targets(pins).fetch(0)
    verdict = Dev::HostReach::Verdict.new(target: target, grant: "gh api -X PUT repos/d3mlabs/unreal-engine/collaborators/d3mlabs-buildhost -f permission=pull")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "runner"] => true, as_runner("true") => true, as_runner("gh", "auth", "status") => true },
      capture_results: { as_runner("gh", "api", "user", "--jq", ".login") => "d3mlabs-buildhost\n" })
    status = build_status(ui: ui, executor: executor, host_identity: host_identity("runner"), operator: "human", pins: pins, reach: reach)

    When
    status.report

    Then "inside the host frame, after the login"
    _ * reach.check(pins) >> [verdict]
    ui.rows.include?([:note, "{{x}} runner cannot read d3mlabs/unreal-engine (this checkout's lock) — gh api -X PUT repos/d3mlabs/unreal-engine/collaborators/d3mlabs-buildhost -f permission=pull", 1])
    ui.rows.include?([:note, "{{v}} runner can read package ghcr.io/d3mlabs/unreal-engine-build-base (this checkout's lock)", 1])
  end

  test "no host reach lines without a lock to read (projectless) or without a gh login to probe with" do
    Given
    out = StringIO.new
    pins = [Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "1", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })]
    reach = typed_mock(Dev::HostReach)
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "runner"] => true })
    status = build_status(out: out, executor: executor, host_identity: host_identity("runner"), pins: pins, reach: reach)

    When
    status.report

    Then
    0 * reach.check
    !out.string.include?("can read")
  end

  # The reach probes run as the runner user the way every other fact
  # does: through `sudo -n` when the operator is someone else, bare with
  # the job's token out of the environment when the operator is the
  # runner user itself (a job). dev#1016: they went through plain `sudo`
  # regardless, so a job read every target of its lock as unreadable.
  test "the default reach factory is HostReach over the identity, probing as the runner user the way status does — through sudo -n for an operator" do
    Given "a status with no reach factory injected, HostReach's own executor intercepted"
    out = StringIO.new
    pins = [Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "1", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })]
    identity = host_identity("svc-runner")
    reach_executor = RecordingReachExecutor.new(reachable: ["repos/d3mlabs/unreal-engine"])
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "svc-runner"] => true, as_runner("true", user: "svc-runner") => true, as_runner("gh", "auth", "status", user: "svc-runner") => true },
      capture_results: { as_runner("gh", "api", "user", "--jq", ".login", user: "svc-runner") => "d3mlabs-buildhost\n" },
    )
    status = build_status(out: out, executor: executor, host_identity: identity, pins: pins, reach_factory: :default, operator: "human")

    When
    status.report

    Then
    1 * Dev::RunnerSetup::Executor.new >> reach_executor
    reach_executor.calls == [as_runner("gh", "api", "repos/d3mlabs/unreal-engine", user: "svc-runner")]
    out.string.include?("✓ svc-runner can read d3mlabs/unreal-engine (this checkout's lock)")
  end

  test "a job on the runner user's own identity probes its lock's reach bare, with the job's token out of the environment (dev#1016)" do
    Given "status run as the runner user, with a lock whose one target the stored login can read"
    out = StringIO.new
    pins = [Dev::Deps::Dependency.new(name: "ue", integration: :gh, group: :build, version: "1", hash: nil, metadata: { "repo" => "d3mlabs/unreal-engine" })]
    reach_executor = RecordingReachExecutor.new(reachable: ["repos/d3mlabs/unreal-engine"])
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "runner"] => true, without_job_token("gh", "auth", "status") => true },
      capture_results: { without_job_token("gh", "api", "user", "--jq", ".login") => "d3mlabs-buildhost\n" },
    )
    status = build_status(out: out, executor: executor, host_identity: host_identity("runner"), pins: pins, reach_factory: :default,
      operator: "runner", host: "JPSFF", host_os: "linux")

    When
    status.report

    Then "no sudo anywhere in the probe; the target reads as readable"
    1 * Dev::RunnerSetup::Executor.new >> reach_executor
    reach_executor.calls == [without_job_token("gh", "api", "repos/d3mlabs/unreal-engine")]
    out.string.include?("✓ runner can read d3mlabs/unreal-engine (this checkout's lock)")
    !out.string.include?("cannot read")
  end

  test "the default identity factory is JobIdentity.for_host over the runner user, the executor and the status's own Ui" do
    Given "a status with no identity factory injected, a confined role declared (its default identity on the host), JobIdentity intercepted at its platform seam"
    ui = RecordingUi.new
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "ai-agent"] => true })
    runner_user = host_identity("svc-runner")
    role = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], confinement: Dev::RunnerRole::Confinement::CONFINED).bind(repo: "d3mlabs/cellbound-3d", version: nil)
    shared_root = Dir.mktmpdir("data-root-")
    built = darwin_identity("ai-agent", executor, shared_root: shared_root, brew: nil, runner_user: "svc-runner")
    status = build_status(ui: ui, executor: executor, host_identity: runner_user, roles: { "ue-farm" => role }, identity_factory: :default)

    When
    status.report

    Then "the identity's facts are the one for_host built, for a checkout that pins no image"
    1 * Dev::JobIdentity.for_host(user: "ai-agent", ui: ui, runner_user: "svc-runner", executor: executor, containerized: false) >> built
    ui.rows.include?([:note, "{{v}} job identity ai-agent exists", 1])

    Cleanup
    FileUtils.rm_rf(shared_root)
  end

  # plans#61: the enclosing checkout's container fact reaches for_host,
  # which on Linux picks the in-container adapter — status reads the same
  # object register converged.
  test "the default identity factory hands for_host the checkout's container fact" do
    Given "a status in a checkout that pins an image, a confined role declared, JobIdentity intercepted at its platform seam"
    ui = RecordingUi.new
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "ai-agent"] => true })
    role = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], confinement: Dev::RunnerRole::Confinement::CONFINED).bind(repo: "d3mlabs/cellbound-3d", version: nil)
    shared_root = Dir.mktmpdir("data-root-")
    built = darwin_identity("ai-agent", executor, shared_root: shared_root, brew: nil, runner_user: ME)
    status = build_status(ui: ui, executor: executor, roles: { "ue-farm" => role }, identity_factory: :default, container_required: true)

    When
    status.report

    Then
    1 * Dev::JobIdentity.for_host(user: "ai-agent", ui: ui, runner_user: nil, executor: executor, containerized: true) >> built
    ui.rows.include?([:note, "{{v}} job identity ai-agent exists", 1])

    Cleanup
    FileUtils.rm_rf(shared_root)
  end

  test "without a host identity (a Mac) the host frame has no runner-user facts, and a slot is expected to run as the operator" do
    Given
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "mac-box")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: ["cellbound-3d"], status: "online") }
    status = build_status(ui: ui, home: home, registry: CannedRegistry.new(&responder))

    When
    status.report

    Then
    ui.rows.take(2) == [
      [:frame, "host: mac1 — joined to no fleet · os: darwin · service: launchd", 0],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
    ]
    ui.rows.include?([:note, "{{v}} slot 1: mac-box · ~/actions-runner-cellbound3d — online · service installed · runs as #{ME}", 1])

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the host frame: the WSL runner host (dev#261) ---------------------

  test "off WSL the host frame has no WSL facts" do
    Given
    ui = RecordingUi.new
    status = build_status(ui: ui, wsl_runner_host: nil)

    When
    status.report

    Then
    ui.rows.none? { |_kind, text, _depth| text.include?("systemd") || text.include?("keepalive") }
  end

  test "a converged WSL runner host: five host facts, every one green" do
    Given
    ui = RecordingUi.new
    wsl = typed_mock(Dev::WslRunnerHost)
    status = build_status(ui: ui, wsl_runner_host: wsl)

    When
    status.report

    Then "inside the host frame, in order"
    _ * wsl.task >> Dev::WslKeepaliveTask.new(distro: "Ubuntu")
    _ * wsl.status >> wsl_status
    first = ui.rows.index([:note, "{{v}} systemd running (the runner service is a systemd unit)", 1])
    ui.rows.slice(first, 5) == [
      [:note, "{{v}} systemd running (the runner service is a systemd unit)", 1],
      [:note, "{{v}} logon keepalive task 'Start-WSL-Ubuntu-Runner' registered", 1],
      [:note, "{{v}} keepalive action holds a session (conhost.exe --headless wsl.exe -d Ubuntu -u root -- sleep infinity)", 1],
      [:note, "{{v}} keepalive task running (a held session keeps Ubuntu up)", 1],
      [:note, "{{v}} Ubuntu autostarts at logon and stays up", 1],
    ]
  end

  test "a bootstrap's fire-and-forget task, not running: each shortfall is a finding with register as the remedy" do
    Given "the task cellbound-3d#280 left: wsl.exe /bin/true, the default limit, Parallel"
    out = StringIO.new
    keepalive = converged_keepalive(running: false, execute: "wsl.exe", arguments: "-d Ubuntu -u root -- /bin/true",
      execution_time_limit: "PT72H", multiple_instances: "Parallel")
    wsl = typed_mock(Dev::WslRunnerHost)
    status = build_status(out: out, wsl_runner_host: wsl)

    When
    status.report

    Then
    _ * wsl.task >> Dev::WslKeepaliveTask.new(distro: "Ubuntu")
    _ * wsl.status >> wsl_status(keepalive: keepalive)
    out.string.include?("✓ logon keepalive task 'Start-WSL-Ubuntu-Runner' registered")
    out.string.include?("✗ keepalive action does not hold a session (wsl.exe -d Ubuntu -u root -- /bin/true) — WSL stops Ubuntu ~20 s after it exits (run `dev runner up`)")
    out.string.include?("✗ keepalive task not running — Ubuntu stops when the last shell closes (run `dev runner up`, or `Start-ScheduledTask -TaskName 'Start-WSL-Ubuntu-Runner'`)")
    out.string.include?("✗ Ubuntu does not autostart and stay up: action does not hold a session (wsl.exe -d Ubuntu -u root -- /bin/true); execution time limit PT72H (the held session would be killed); multiple instances Parallel, not IgnoreNew (run `dev runner up`)")
  end

  test "no keepalive task: one finding, the distro does not start at logon" do
    Given
    out = StringIO.new
    wsl = typed_mock(Dev::WslRunnerHost)
    status = build_status(out: out, wsl_runner_host: wsl)

    When
    status.report

    Then
    _ * wsl.task >> Dev::WslKeepaliveTask.new(distro: "Ubuntu")
    _ * wsl.status >> wsl_status(keepalive: Dev::WslKeepaliveTask::Observed::ABSENT)
    out.string.include?("✗ logon keepalive task 'Start-WSL-Ubuntu-Runner' missing — Ubuntu does not start at logon (run `dev runner up`)")
    !out.string.include?("holds a session")
  end

  test "systemd is reported as running, awaiting a restart, or not enabled" do
    Given
    out = StringIO.new
    wsl = typed_mock(Dev::WslRunnerHost)
    status = build_status(out: out, wsl_runner_host: wsl)

    When
    status.report

    Then
    _ * wsl.task >> Dev::WslKeepaliveTask.new(distro: "Ubuntu")
    _ * wsl.status >> wsl_status(systemd_configured: configured, systemd_active: active)
    out.string.include?(line)

    Where
    configured | active | line
    true       | true   | "✓ systemd running (the runner service is a systemd unit)"
    true       | false  | "✗ systemd enabled in /etc/wsl.conf but not running — `wsl --shutdown` from Windows, then start the distro"
    false      | false  | "✗ systemd not enabled in /etc/wsl.conf — the runner service cannot be installed (run `dev runner up`)"
  end

  test "without interop (a service, an ssh login) the keepalive is unknown — neither glyph — and the line says where to ask from" do
    Given
    ui = RecordingUi.new
    wsl = typed_mock(Dev::WslRunnerHost)
    status = build_status(ui: ui, wsl_runner_host: wsl)

    When
    status.report

    Then
    _ * wsl.task >> Dev::WslKeepaliveTask.new(distro: "Ubuntu")
    _ * wsl.status >> wsl_status(keepalive: nil)
    ui.rows.include?([:note, "{{?}} logon keepalive 'Start-WSL-Ubuntu-Runner': cannot tell from this session (no WSL interop — a service or an ssh login) — run `dev runner status` from a shell opened in the distro on the Windows desktop", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("keepalive task") && text.include?("{{x}}") }
  end

  # dev#571: a job under the runner's systemd service has neither interop
  # nor WSL_DISTRO_NAME, so the keepalive's task cannot even be named
  # there; the fact is unknown and the ledger goes on to the posture.
  test "a session that names no distro (a service) reads the keepalive as unknown, nameless, and the ledger goes on" do
    Given "a WSL runner host without interop whose task cannot be built"
    ui = RecordingUi.new
    wsl = typed_mock(Dev::WslRunnerHost)
    status = build_status(ui: ui, wsl_runner_host: wsl, host: "box", host_os: "linux")

    When
    status.check

    Then
    _ * wsl.task >> raises(Dev::WslHost::DistroUnknownError, "WSL_DISTRO_NAME is not set")
    _ * wsl.status >> wsl_status(keepalive: nil)
    ui.rows == [
      [:frame, "host: box — joined to no fleet · os: linux · service: systemd", 0],
      [:note, "{{v}} systemd running (the runner service is a systemd unit)", 1],
      [:note, "{{?}} logon keepalive: cannot tell from this session (no WSL interop — a service or an ssh login) — run `dev runner status` from a shell opened in the distro on the Windows desktop", 1],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
      [:note, "posture: 0 slots · 3 facts · 0 drifted", 0],
    ]
  end

  # --- the host frame: the agent host --------------------------------------

  test "an agent family puts the agent host's facts in the host frame, and each slot's _work tree in its own line" do
    Given "an agent enrollment over an all-green host"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    runner_dir = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "mac-box")
    shared_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(
      probe_results: ALL_GREEN_PROBES,
      capture_results: {
        ["stat", "-f", "%Sg %Sp", File.join(runner_dir, "_work")] => "dev drwxrwsr-x\n",
        ["stat", "-f", "%Sg %Sp", shared_root] => "dev drwxrwsr-x\n",
        ["stat", "-f", "%Sg %Sp", "/opt/homebrew/var/homebrew/locks"] => "dev drwxrwsr-x\n",
        ["ls", "-led", "/opt/homebrew/var/homebrew/locks"] => " 0: group:dev allow list,add_file,add_subdirectory,file_inherit\n",
        AGENT_SUDO_LIST => AGENT_RULES_HEADER,
      },
    )
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 42, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(
      ui: ui, home: home, registry: CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev"], &responder),
      executor: executor, shared_root: shared_root,
      brew: HUMAN_BREW, runner_user: "human", container_required: true,
    )

    When
    status.report

    Then "every agent host fact reads ok inside the host frame"
    ui.rows.take(10) == [
      [:frame, "host: mac1 — joined to no fleet · os: darwin · service: launchd", 0],
      [:note, "{{v}} job identity ai-agent exists", 1],
      [:note, "{{v}} human in the dev group", 1],
      [:note, "{{v}} ai-agent in the dev group", 1],
      [:note, "{{v}} runner → ai-agent sudoers edge (human → ai-agent, NOPASSWD:SETENV)", 1],
      [:note, "{{v}} no brew edge (#{NO_BREW_EDGE_REASON})", 1],
      [:note, "{{v}} data root #{shared_root} shared with group dev (setgid)", 1],
      [:note, "{{v}} brew lock dir /opt/homebrew/var/homebrew/locks shared with group dev (setgid, locks inherit the group's write)", 1],
      [:note, "{{v}} colima installed (container engine)", 1],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
    ]

    # the slot's _work tree is the slot's fact, in the family frame, and it
    # holds (the slot's one finding is that it runs as this test's user,
    # not the identity's "human")
    ui.rows.none? { |_kind, text, depth| depth == 1 && text.include?("_work") && !text.include?("mac-box") }
    ui.rows.none? { |_kind, text, _depth| text.include?("_work tree not cooperative") }
    ui.rows.none? { |_kind, text, _depth| text.include?("{{x}}") && !text.include?("mac-box") }

    Cleanup
    FileUtils.rm_rf([home, shared_root])
  end

  # plans#59: the same facts on a Linux dev host, read with that platform's
  # probes through the Linux adapter — the runner user is dev#310's, the
  # engine fact says there is none to have.
  test "inspects a Linux agent host through the Linux adapter: the same facts, the runner user as the grantor, no engine" do
    Given "an agent enrollment on an all-green Linux host, for a repo that pins an image"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    runner_dir = write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box")
    data_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "ai-agent"] => true, ["sudo", "-n", "-u", "ai-agent", "true"] => true },
      capture_results: {
        ["id", "-nG", "runner"] => "runner docker dev\n",
        ["id", "-nG", "ai-agent"] => "ai-agent dev\n",
        ["stat", "-c", "%G %A", File.join(runner_dir, "_work")] => "dev drwxrwsr-x\n",
        ["stat", "-c", "%G %A", data_root] => "dev drwxrwsr-x\n",
        ["stat", "-c", "%G %A", "/home/linuxbrew/.linuxbrew/var/homebrew/locks"] => "dev drwxrwsr-x\n",
        ["getfacl", "-d", "-c", "-p", "/home/linuxbrew/.linuxbrew/var/homebrew/locks"] => "user::rwx\ngroup::rwx\nother::r-x\n",
        AGENT_SUDO_LIST => AGENT_RULES_HEADER,
      },
    )
    identity = Dev::JobIdentity::Linux.new(
      ui: RecordingUi.new, user: "ai-agent", runner_user: "runner", executor: executor, data_root: data_root, tap: nil,
      brew_executable: "/home/linuxbrew/.linuxbrew/bin/brew", owner_of: ->(_path) { "runner" },
    )
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    registry = CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev"], &responder)
    status = build_status(out: out, home: home, registry: registry, executor: executor, identity: identity, container_required: true)

    When
    status.report

    Then "every host fact reads ok but the engine, which names where the agent runs instead"
    out.string.include?("✓ job identity ai-agent exists")
    out.string.include?("✓ runner in the dev group")
    out.string.include?("✓ ai-agent in the dev group")
    out.string.include?("✓ runner → ai-agent sudoers edge (runner → ai-agent, NOPASSWD:SETENV)")
    out.string.include?("✓ no brew edge (#{NO_BREW_EDGE_REASON})")
    out.string.include?("✓ data root #{data_root} shared with group dev (setgid)")
    out.string.include?("✓ brew lock dir /home/linuxbrew/.linuxbrew/var/homebrew/locks shared with group dev (setgid, locks inherit the group's write)")
    out.string.include?("✗ engine: ")
    out.string.include?("JobIdentity::InContainer")
    !out.string.include?("_work tree not cooperative")
    out.string.scan("✗ engine:").length == 1

    Cleanup
    FileUtils.rm_rf([home, data_root])
  end

  # plans#61: on a Linux host whose checkout pins an image the project's
  # container is the identity. Status reads the facts that identity has —
  # the runner user in the group, the data root, the in-container engine
  # fact — and none it has not: no user to exist, no sudoers edge to it,
  # no brew lock dir of its own. The family's record names the identity
  # (no user is on the host to stand in for it), as it does under --check.
  test "inspects a Linux in-container host: the runner user's membership, the data root and the in-container fact; no user, no edge, no brew locks" do
    Given "a repo-scoped agent slot recorded with its job identity, on a Linux host with no ai-agent user, for a repo that pins an image"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    runner_dir = write_runner(home, "actions-runner-agent", scope: "JPDuchesne/snappy", name: "box-agent")
    write_registration(runner_dir, checkout: "/home/jp/src/snappy", repo: "JPDuchesne/snappy", org: false, role: "agent", confined_as: "ai-agent")
    data_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "ai-agent"] => false },
      capture_results: {
        ["id", "-nG", "runner"] => "runner docker dev\n",
        ["stat", "-c", "%G %A", File.join(runner_dir, "_work")] => "dev drwxrwsr-x\n",
        ["stat", "-c", "%G %A", data_root] => "dev drwxrwsr-x\n",
      },
    )
    identity = Dev::JobIdentity::InContainer.new(ui: RecordingUi.new, user: "ai-agent", runner_user: "runner", executor: executor, data_root: data_root)
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(&responder), executor: executor, identity: identity, container_required: true, host_os: "linux")

    When
    status.report

    Then "the host frame carries the identity's three facts and nothing of a user"
    out.string.include?("✓ runner in the dev group")
    out.string.include?("✓ data root #{data_root} shared with group dev (setgid)")
    out.string.include?("✓ #{Dev::JobIdentity::InContainer::IN_CONTAINER_FACT}")
    !out.string.include?("job identity ai-agent exists")
    !out.string.include?("ai-agent in the dev group")
    !out.string.include?("→ ai-agent sudoers edge")
    !out.string.include?("brew edge")
    !out.string.include?("brew lock dir")
    !out.string.include?("_work tree not cooperative")
    !out.string.include?("✗ ")

    Cleanup
    FileUtils.rm_rf([home, data_root])
  end

  # dev#365 / dev#569: the drop-in is root-owned 0440, so the agent's rules
  # are read the way a job exercises them — through the runner → agent
  # edge, `-n`, list-only. No brew rule is the converged state; one that
  # runs brew as anyone, whatever its tags or path (a drop-in from before
  # the edge was retired, or a realpath one), is drift register rewrites.
  test "the agent's own sudo rules decide the brew edge fact — #{what}" do
    Given "an agent enrollment on a host where the agent's rules list #{what}"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box")
    executor = CannedStatusExecutor.new(
      probe_results: { ["sudo", "-n", "-u", "ai-agent", "true"] => true },
      capture_results: { AGENT_SUDO_LIST => rules },
    )
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(&responder), executor: executor, brew: HUMAN_BREW, runner_user: "human")

    When
    status.report

    Then "the runner → agent edge reads ok, and the brew edge line names the shape found"
    out.string.include?("✓ runner → ai-agent sudoers edge (human → ai-agent, NOPASSWD:SETENV)")
    out.string.include?(expected)

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                                     | rules                                                          | expected
    "no rules (the retired edge's absence)"  | AGENT_RULES_HEADER                                             | "✓ no brew edge (#{NO_BREW_EDGE_REASON})"
    "nothing at all (sudo -l refused)"       | ""                                                             | "✓ no brew edge (#{NO_BREW_EDGE_REASON})"
    "the retired edge, tags in sudo's order" | agent_rule("(human) SETENV: NOPASSWD: /opt/homebrew/bin/brew") | brew_edge_drift("(human) SETENV: NOPASSWD: /opt/homebrew/bin/brew")
    "a pre-dev#361 edge without SETENV"      | agent_rule("(human) NOPASSWD: /opt/homebrew/bin/brew")         | brew_edge_drift("(human) NOPASSWD: /opt/homebrew/bin/brew")
    "a realpath brew, as the runner user"    | agent_rule("(runner) SETENV: NOPASSWD: #{LINUXBREW_REALPATH}") | brew_edge_drift("(runner) SETENV: NOPASSWD: #{LINUXBREW_REALPATH}")
    "a rule for something other than brew"   | agent_rule("(human) NOPASSWD: /usr/bin/true")                  | "✓ no brew edge (#{NO_BREW_EDGE_REASON})"
  end

  test "a refused runner → agent probe is the finding: one red line, no prompt, and the agent's rules are not read" do
    Given "an agent enrollment on a host whose drop-in grants the operator nothing"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box")
    executor = CannedStatusExecutor.new(probe_results: { ["sudo", "-n", "-u", "ai-agent", "true"] => false })
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(&responder), executor: executor, brew: HUMAN_BREW)

    When
    status.report

    Then
    out.string.include?("✗ runner → ai-agent sudoers edge missing (#{ME} → ai-agent, NOPASSWD:SETENV) — ai-agent's rules cannot be read without it (run `dev runner up`)")
    !out.string.include?("brew edge (")
    !out.string.include?("brew edge present")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a brewless host reads the same no-brew-edge fact: the posture does not depend on the prefix" do
    Given "an agent enrollment on a brewless host"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box")
    executor = CannedStatusExecutor.new(probe_results: { ["sudo", "-n", "-u", "ai-agent", "true"] => true })
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(&responder), executor: executor, brew: nil)

    When
    status.report

    Then
    out.string.include?("✓ no brew edge (#{NO_BREW_EDGE_REASON})")
    !out.string.include?("brew lock dir")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "flags every missing agent host fact, the slot's _work tree among the slot's own" do
    Given "an agent enrollment over a cold host"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box")
    absent_root = Dir.mktmpdir("absent-root-")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(
      out: out, home: home, registry: CannedRegistry.new(group: CannedRegistry::AI_FLOW_GROUP, repos: ["d3mlabs/dev"], &responder),
      shared_root: File.join(absent_root, "absent"),
      container_required: true,
    )

    When
    status.report

    Then "the host frame carries a failure marker per host fact (user, two memberships, the edge, shared root, engine), the slot one of its own"
    out.string.include?("✗ slot 1: box · ~/actions-runner-x — _work tree not cooperative (group dev, setgid) (#{REGISTER_AGENT} to repair, or `dev runner unregister d3mlabs:ai-flow:agent:1` to retire it)")
    out.string.scan("✗ ").length == 7

    Cleanup
    FileUtils.rm_rf([home, absent_root])
  end

  test "the engine line appears only when the served repo builds in a container" do
    Given "an agent enrollment without a container"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: AGENT_LABELS, status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(&responder), container_required: false)

    When
    status.report

    Then
    !out.string.include?("colima")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "no agent host facts without an agent family" do
    Given
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP, &responder))

    When
    status.report

    Then
    !out.string.include?("job identity")
    !out.string.include?("_work")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "the agent host's facts are inspected when the agent user is on the host, with no agent family enrolled" do
    Given "an orchestrator-only host whose agent user exists (register converged it; the agent slots were retired)"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "ai-agent"] => true })
    responder = ->(_scope, _name) { Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-orchestrator"], status: "online") }
    status = build_status(out: out, home: home, registry: CannedRegistry.new(group: CannedRegistry::ORCHESTRATOR_GROUP, &responder), executor: executor)

    When
    status.report

    Then "the agent host facts land, the user green and the rest red"
    out.string.include?("✓ job identity ai-agent exists")
    out.string.include?("✗ runner → ai-agent sudoers edge missing")

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- --check (dev#571): the host's posture alone, GitHub not asked ---------

  # A job runs this after every `dev up`, on its own identity: the host
  # frame and the posture, nothing GitHub would have to be asked for. The
  # roles enrolled are read from the records' pools, as for a slot GitHub
  # has lost — an org agent family names its pool.
  test "--check renders the host frame and the posture alone — no family frame — and never asks GitHub when every fact holds" do
    Given "a green Linux agent host with an org agent family and the orchestrator pool, and a registry that must not be asked"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-orchestrator", scope: "d3mlabs", name: "box-orchestrator", pool: "ai-orchestrator")
    registry = CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" }
    data_root = Dir.mktmpdir("data-root-")
    executor = CannedStatusExecutor.new(
      probe_results: { ["id", "-u", "ai-agent"] => true, ["sudo", "-n", "-u", "ai-agent", "true"] => true },
      capture_results: {
        ["id", "-nG", "runner"] => "runner docker dev\n",
        ["id", "-nG", "ai-agent"] => "ai-agent dev\n",
        ["stat", "-c", "%G %A", data_root] => "dev drwxrwsr-x\n",
        AGENT_SUDO_LIST => AGENT_RULES_HEADER,
      },
    )
    identity = Dev::JobIdentity::Linux.new(
      ui: RecordingUi.new, user: "ai-agent", runner_user: "runner", executor: executor, data_root: data_root, tap: nil, brew_executable: nil,
      owner_of: ->(_path) { "runner" },
    )
    status = build_status(ui: ui, home: home, registry: registry, executor: executor, identity: identity, host: "box", host_os: "linux")

    When
    status.check

    Then "the ledger is the host frame's facts and the posture; the slots are counted, not inspected"
    ui.rows == [
      [:frame, "host: box — joined to no fleet · os: linux · service: systemd", 0],
      [:note, "{{v}} job identity ai-agent exists", 1],
      [:note, "{{v}} runner in the dev group", 1],
      [:note, "{{v}} ai-agent in the dev group", 1],
      [:note, "{{v}} runner → ai-agent sudoers edge (runner → ai-agent, NOPASSWD:SETENV)", 1],
      [:note, "{{v}} no brew edge (#{NO_BREW_EDGE_REASON})", 1],
      [:note, "{{v}} data root #{data_root} shared with group dev (setgid)", 1],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
      [:note, "posture: 2 slots · 7 facts · 0 drifted", 0],
    ]

    Cleanup
    FileUtils.rm_rf([home, data_root])
  end

  test "--check raises PostureDriftError once the ledger is printed, when a fact is red — the message sums the drift and points at the lines" do
    Given "an org agent family on a cold host"
    ui = RecordingUi.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registry = CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" }
    absent_root = Dir.mktmpdir("absent-root-")
    status = build_status(ui: ui, home: home, registry: registry, shared_root: File.join(absent_root, "absent"))

    When
    error = assert_raises(Dev::RunnerStatus::PostureDriftError) { status.check }

    Then "the host frame and the posture were rendered before the raise, and the message names the count"
    ui.rows.fetch(0) == [:frame, "host: mac1 — joined to no fleet · os: darwin · service: launchd", 0]
    ui.rows.include?([:note, "{{x}} job identity ai-agent exists", 1])
    ui.rows.last == [:note, "posture: 1 slot · 6 facts · 5 drifted", 0]
    error.message == "host posture: 5 of 6 facts drifted — the red lines above name each remedy (`dev runner up` converges the host; `dev up` the tooling)"

    Cleanup
    FileUtils.rm_rf([home, absent_root])
  end

  test "--check on a host with no enrollments and nothing drifted returns quietly" do
    Given
    ui = RecordingUi.new
    status = build_status(ui: ui, registry: CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" })

    When
    status.check

    Then
    ui.rows == [
      [:frame, "host: mac1 — joined to no fleet · os: darwin · service: launchd", 0],
      [:note, "{{v}} no org Brewfile shipped (nothing to check)", 1],
      [:note, "posture: 0 slots · 1 fact · 0 drifted", 0],
    ]
  end

  # The Mac's cellbound-3d slot: a repo-scoped agent family records no
  # pool (Default), so without GitHub its role reads as a build host — the
  # agent user on the host is what says the host is an agent host.
  test "--check inspects the agent host through the agent user when the only agent family is repo-scoped (its record names no pool)" do
    Given "a repo-scoped agent slot and the agent user on the host, the edge missing"
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "mac-agent")
    executor = CannedStatusExecutor.new(probe_results: { ["id", "-u", "ai-agent"] => true, ["sudo", "-n", "-u", "ai-agent", "true"] => false })
    registry = CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" }
    status = build_status(out: out, home: home, registry: registry, executor: executor)

    When
    error = assert_raises(Dev::RunnerStatus::PostureDriftError) { status.check }

    Then
    out.string.include?("✓ job identity ai-agent exists")
    out.string.include?("✗ runner → ai-agent sudoers edge missing")
    error.message.start_with?("host posture: ")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "--check skips a build-host-only machine's agent facts: no agent family, no agent user" do
    Given
    out = StringIO.new
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box")
    status = build_status(out: out, home: home, registry: CannedRegistry.new { |_scope, name| raise "GitHub was asked about #{name}" })

    When
    status.check

    Then
    !out.string.include?("job identity")
    out.string.include?("posture: 1 slot · 1 fact · 0 drifted")

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- the host frame: the tooling -------------------------------------------

  test "host tooling reads the org Brewfile check — #{what}" do
    Given
    out = StringIO.new
    brewfile = existing_file
    executor = CannedStatusExecutor.new(probe_results: { ["brew", "bundle", "check", "--file=#{brewfile}"] => converged })
    status = build_status(out: out, executor: executor, brewfile_path: brewfile)

    When
    status.report

    Then
    out.string.include?(expected.call(brewfile))

    Where
    what        | converged | expected
    "converged" | true      | ->(path) { "✓ host tooling matches #{path} (dev #{Dev::Version.current})" }
    "behind"    | false     | ->(path) { "✗ host tooling behind #{path} (dev #{Dev::Version.current}) — run `dev up`" }
  end

  # dev#613: the host half is the prefix owner's to converge (HostService
  # skips the layer for anyone else), so on a Linux host handed over the
  # remedy is `dev up` as the runner user — spelled with the name the host
  # resolves, outside a checkout — and the reader's own `dev up` when the
  # reader owns the prefix (a job as the runner user, a host not handed
  # over).
  test "a tooling line behind on a Linux host names the by-hand `dev up` as the prefix's owner — #{what}" do
    Given "a Brewfile the host is behind, and #{what}"
    out = StringIO.new
    brewfile = existing_file
    executor = CannedStatusExecutor.new(probe_results: { ["brew", "bundle", "check", "--file=#{brewfile}"] => false, ["id", "-u", name] => true })
    identity = host_identity(name, brew: "/home/linuxbrew/.linuxbrew/bin/brew", owner_of: ->(_path) { owner })
    status = build_status(out: out, executor: executor, brewfile_path: brewfile, host_identity: identity, operator: operator, host: "box", host_os: "linux")

    When
    status.report

    Then
    out.string.include?("✗ host tooling behind #{brewfile} (dev #{Dev::Version.current}) — #{remedy}")

    Where
    what                                                | name     | owner        | operator     | remedy
    "the prefix ci's, read by the operator"             | "ci"     | "ci"         | "jpduchesne" | "`sudo -iu ci dev up` (outside a checkout)"
    "the prefix runner's, read by the operator"         | "runner" | "runner"     | "jpduchesne" | "`sudo -iu runner dev up` (outside a checkout)"
    "the prefix ci's, read by ci itself (a job)"        | "ci"     | "ci"         | "ci"         | "run `dev up`"
    "the prefix the operator's own (not handed over)"   | "runner" | "jpduchesne" | "jpduchesne" | "run `dev up`"
  end

  # dev#613: on a host handed to ci, status used to build its host
  # identity on the rule's default and report `runner user runner missing`
  # while probing the wrong user's login. The identity's name now comes
  # from the prefix's owner (RunnerUser.for_host), and every host fact and
  # remedy is spelled with it.
  test "on a host handed to ci, the host frame reads ci throughout: the user, its toolchain, its login's probes and remedies" do
    Given "the identity the host resolves on a prefix owned by ci (the rule's default user is nowhere on it), with no gh login"
    out = StringIO.new
    executor = CannedStatusExecutor.new(probe_results: {
      ["id", "-u", "ci"] => true, as_runner("true", user: "ci") => true, as_runner("gh", "auth", "status", user: "ci") => false,
    })
    identity = host_identity("ci", brew: "/home/linuxbrew/.linuxbrew/bin/brew", owner_of: ->(_path) { "ci" })
    status = build_status(out: out, executor: executor, host_identity: identity, host: "box", host_os: "linux")

    When
    status.report

    Then
    out.string.include?("✓ runner user ci exists")
    out.string.include?("✓ toolchain: /home/linuxbrew/.linuxbrew owned by ci")
    out.string.include?("✗ no gh login — `sudo -iu ci gh auth login --with-token`")
    !out.string.include?("user runner")
    !out.string.include?("sudo -iu runner")
  end

  test "the default Brewfile location sits beside the system config, when one exists" do
    Given "the machine's real settings layer"
    path = Dev::RunnerStatus.default_brewfile_path

    Expect "brewless machines get nil; deployments get the etc sibling"
    path.nil? || path.end_with?("/Brewfile")
  end

  private

  # The dirs the helpers make for themselves (a status's home, its shared
  # root, its fleet records, a host identity's home, an identity's paths)
  # live under one scratch dir per test, gone at teardown.
  def teardown
    FileUtils.rm_rf(@scratch) if @scratch
    super
  end

  def scratch
    @scratch ||= Dir.mktmpdir("runner-status-")
  end

  def existing_file
    path = File.join(Dir.mktmpdir("existing-file-", scratch), "present")
    File.write(path, "x")
    path
  end

  # The recorded rows from the frame of that title on.
  def rows_from(ui, frame_title)
    ui.rows.drop_while { |row| row != [:frame, frame_title, 0] }
  end

  # The one frame's rows: from its title to the next frame at the top.
  def frame_rows(ui, frame_title)
    title, *rest = rows_from(ui, frame_title)
    [title, *rest.take_while { |kind, _text, depth| !(kind == :frame && depth.zero?) }]
  end

  def red_rows_of(ui, frame_title)
    frame_rows(ui, frame_title).select { |_kind, text, _depth| text.include?("{{x}}") }
  end

  # A .runner record the way config.sh writes it (UTF-8 BOM + JSON), with
  # svc.sh's `.service` marker unless `service: false`.
  # A converged slot's dir. On the Mac rule (the default host here) its
  # `.env` carries the jobs' gh token (JobGhToken); `env:` replaces the
  # whole file, nil leaves none.
  def write_runner(home, dir_name, scope:, name:, pool: nil, service: true, env: "LANG=C\nGH_TOKEN=ghp_machine\n")
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => 1, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    File.write(File.join(dir, ".service"), "actions.runner.#{scope.tr("/", "-")}.#{name}.service") if service
    File.write(File.join(dir, ".env"), env) if env
    dir
  end

  # The record `dev runner join` writes beside a fleet's management slot (dev#1208).
  def management_registration(fleet: "d3mlabs/fleet")
    Dev::SlotRegistration.new(
      checkout: nil, repo: fleet, org: false, role: Dev::RunnerRole::MANAGEMENT_NAME, repo_given: false, confined_as: nil,
      dev_version: Dev::Version.current, fleet: fleet,
    )
  end

  # A runner download the way `register` leaves one before config.sh, or
  # `unregister` after: the executable entry script, no `.runner`.
  def write_download(home, dir_name)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "config.sh"), "#!/bin/sh\n")
    File.chmod(0o755, File.join(dir, "config.sh"))
    dir
  end

  # The Darwin identity's `_work` stat answers for cooperative trees under
  # each of the dirs, created on the way.
  def cooperative_work_trees(home, *dir_names)
    dir_names.to_h do |dir_name|
      work = File.join(home, dir_name, "_work")
      FileUtils.mkdir_p(work)
      [["stat", "-f", "%Sg %Sp", work], "dev drwxrwsr-x\n"]
    end
  end

  # `gh api user -i` headers for a token expiring in `days`.
  def expiring_in(days)
    "HTTP/2.0 200 OK\nGithub-Authentication-Token-Expiration: #{(Date.today + days).iso8601} 15:00:00 UTC\n\n{}"
  end

  # The host rule's user as status sees it: a name and a home.
  def host_identity(name, home: Dir.mktmpdir("runner-home-", scratch), brew: nil, owner_of: ->(_path) { name })
    Dev::RunnerUser.new(name: name, home_of: ->(_user) { home }, brew: brew, path: HOST_PATH, owner_of: owner_of, ui: RecordingUi.new)
  end

  # A probe as the runner user, the way status runs them: never prompting
  # (`-n`), in the runner user's home, on the host's PATH.
  def as_runner(*cmd, user: "runner")
    ["sudo", "-n", "-u", user, "-H", "env", "-C", "/", "PATH=#{HOST_PATH}", *cmd]
  end

  # A gh probe made bare by the runner user itself (a job), with the job's
  # token out of the environment so the stored login answers.
  def without_job_token(*cmd)
    ["env", "-u", "GH_TOKEN", "-u", "GITHUB_TOKEN", *cmd]
  end

  # The WSL runner host's facts as status reads them: the distro's keepalive
  # task and the facts it would re-derive (dev#261).
  def wsl_status(systemd_configured: true, systemd_active: true, keepalive: converged_keepalive)
    Dev::WslRunnerHost::Status.new(
      systemd_configured: systemd_configured, systemd_active: systemd_active,
      interop: !keepalive.nil?, keepalive: keepalive,
    )
  end

  def converged_keepalive(**overrides)
    Dev::WslKeepaliveTask::Observed.new(**{
      present: true, running: true, execute: "conhost.exe",
      arguments: "--headless wsl.exe -d Ubuntu -u root -- sleep infinity",
      at_logon: true, execution_time_limit: "PT0S", multiple_instances: "IgnoreNew",
    }.merge(overrides))
  end

  # The job identity status reads a user's facts through: by default a
  # Mac's, over the same canned executor, with `runner_user` as the runner
  # user — this test's user by default, since it owns the enrollment dirs;
  # "human" where the sudoers edge's grantor must differ from the identity
  # — a brew (if any) whose prefix is that user's, and no tap.
  def darwin_identity(user, executor, shared_root:, brew:, runner_user:)
    Dev::JobIdentity::Darwin.new(
      ui: RecordingUi.new, user: user, runner_user: runner_user, executor: executor, data_root: shared_root,
      home_dev: File.join(Dir.mktmpdir("home-dev-", scratch), "absent"), launch_agents_dir: Dir.mktmpdir("launch-agents-", scratch),
      brew_executable: brew, owner_of: ->(_path) { runner_user }, tap: nil,
    )
  end

  # The roles at hand default to the aliases — ai-flow's agent and
  # orchestrator as they were builtin — so a host's slots read as they did;
  # `identity:` is one adapter for every user (a Linux host's), else the
  # Mac's per user. The operator is the runner user on a Mac: the same name
  # by default, since every slot is expected to run as it.
  def build_status(out: StringIO.new, ui: Dev::NoUi.new(out: out), home: Dir.mktmpdir("operator-home-", scratch), registry: CannedRegistry.new,
                   executor: CannedStatusExecutor.new, shared_root: Dir.mktmpdir("data-root-", scratch), brew: nil, runner_user: ME, identity: nil,
                   identity_factory: ->(user) { identity || darwin_identity(user, executor, shared_root: shared_root, brew: brew, runner_user: runner_user) },
                   roles: AI_FLOW_ROLES, brewfile_path: nil,
                   container_required: false, host_identity: nil, pins: [], repo: nil, reach: nil, reach_factory: ->(_identity) { reach },
                   wsl_runner_host: nil, host: "mac1", host_os: "darwin", operator: runner_user, steps: RecordingSteps.new,
                   recorded_roles: Dev::RunnerStatus::NO_RECORDED_ROLES,
                   host_records: Dev::Fleet::HostRecord::Store.new(dir: File.join(Dir.mktmpdir("host-records-", scratch), "fleets")),
                   operator_edge: nil)
    # :default leaves RunnerStatus's own factory in place.
    reach_wiring = reach_factory == :default ? {} : { reach_factory: reach_factory }
    identity_wiring = identity_factory == :default ? {} : { identity_factory: identity_factory }
    edge_wiring = operator_edge ? { operator_edge_factory: ->(_runner_user) { operator_edge } } : {}
    Dev::RunnerStatus.new(
      pins: pins,
      repo: repo,
      steps: steps,
      host_records: host_records,
      **edge_wiring,
      **reach_wiring,
      **identity_wiring,
      # The WSL runner host (dev#261): nil is any host but a WSL2 distro.
      wsl_runner_host: wsl_runner_host,
      discovery: Dev::RunnerDiscovery.new(home: home),
      registry: registry,
      ui: ui,
      executor: executor,
      operator: operator,
      host: host,
      host_os: host_os,
      host_identity: host_identity,
      roles: roles,
      recorded_roles: recorded_roles,
      brewfile_path: brewfile_path,
      container_required: container_required,
    )
  end
end

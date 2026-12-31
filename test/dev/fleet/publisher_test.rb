# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet"
require "dev/lifecycle"
require "dev/runner_groups"
require "fileutils"
require "open3"
require "pathname"
require "support/fake_fleet_github"
require "support/fake_gh"
require "support/fleet_fixtures"
require "support/recording_ui"
require "time"
require "tmpdir"

# The `runners` channel end to end against a fake GitHub (dev#1084): the
# groups written in order, one dispatch per joined host and none for a
# host that has not, the watch, the receipt and its facts; `--dry-run`
# writing nothing and dispatching `plan`; `--wait`; `--release V`; what
# `deploy status` reads back; and each refusal.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::PublisherTest < Minitest::Test
  include FleetFixtures

  PUBLISHER = Dev::Fleet::Publisher
  ORG = "d3mlabs"
  NOON = Time.utc(2026, 12, 31, 12, 0, 0)
  TRACK = Dev::Lifecycle::Track::Live
  RUNS = "https://github.com/d3mlabs/fleet/actions/runs"

  def setup
    @root = Pathname(Dir.mktmpdir("fleet-publisher-"))
    @github = FakeFleetGithub.new
    @gh = FakeGh.new
    @ui = RecordingUi.new
    @slept = []
    @now = NOON
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # Time advances only as a watch sleeps.
  def sleep_through(seconds)
    @slept << seconds
    @now += seconds
  end

  # The publisher over the fakes.
  def publisher
    runs = Dev::Fleet::HostRuns.new(
      registry: @github, runs: Dev::Lifecycle::WorkflowRuns.new(gh: @gh, sleeper: ->(seconds) { @slept << seconds }),
      clock: -> { @now }, nonce: -> { "e723" }, sleeper: method(:sleep_through).to_proc,
    )
    groups = Dev::Fleet::GroupDeployer.new(groups: Dev::RunnerGroups.new(registry: @github), reader: Dev::Fleet::Enrolled::GroupReader.new(registry: @github))
    PUBLISHER.new(project_root: @root, ui: @ui, groups: groups, runs: runs)
  end

  def fleet_declaration
    Dev::Lifecycle::TargetDeclaration.new(name: "fleet", desc: "the plan", builder: Dev::Lifecycle::BuilderSpec::Fleet.new)
  end

  def fleet_target
    Dev::Lifecycle::Target.parse("fleet", [fleet_declaration])
  end

  def channel(options: {})
    Dev::Lifecycle::Channel.new(
      name: "runners", accepts: [Dev::Lifecycle::TargetPattern.parse("fleet", [fleet_declaration])],
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "runners"), options: options,
    )
  end

  # A plan over the hosts named, each holding one agent slot.
  def plan_over(*hosts, version: GENERATION)
    PLAN.new(
      generation: PLAN::Generation.new(fleet: FLEET, version: version, roles: { "ai-flow" => PLAN::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") }),
      hosts: hosts.map { |host| PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: host), families: [agent_family(1)]) },
      groups: [agent_group],
    )
  end

  # The release's shipment: the plan zipped as `dev release` ships it,
  # named `fleet-<version>.zip` under the release's tag.
  def released(plan)
    version = plan.generation.version
    stage = @root / "stage-#{version}"
    stage.mkpath
    (stage / Dev::Fleet::Plan::FILE_NAME).write(plan.render)
    zip = @root / "fleet-#{version}.zip"
    _out, err, status = Open3.capture3("zip", "-q", "-r", zip.to_s, ".", chdir: stage.to_s)
    raise "zip failed: #{err}" unless status.success?

    entry = Dev::Lifecycle::Manifest::Release::Archive.new(
      target: fleet_target, name: zip.basename.to_s, sha256: "cd" * 32, build_id: Dev::Lifecycle::BuildId.new("#{version}+3f2a1c9d8e7b"),
    )
    Dev::Lifecycle::Shipment.of_release(entry, archive: zip, tag: Dev::Lifecycle::ReleaseTag.new(version), sha: "3f2a1c9d8e7b4455")
  end

  # A working artifact from the store: the plan a `dev build fleet` left.
  def from_store(plan)
    dir = @root / "store" / "fleet"
    dir.mkpath
    (dir / Dev::Fleet::Plan::FILE_NAME).write(plan.render)
    state = Dev::Lifecycle::GitState.new(sha: "3f2a1c9d8e7b", dirty: false)
    manifest = Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.6", now: NOON),
      target: fleet_target, state:, packaged_at: NOON, builder: "fleet", builder_version: "1",
      build_id: Dev::Lifecycle::BuildId.derive(state:, semver: GENERATION, now: NOON),
      archive: "fleet.zip", archive_sha256: "ab" * 32,
    )
    Dev::Lifecycle::Shipment.of_artifact(Dev::Lifecycle::Artifact.new(dir:, manifest:), exports: [])
  end

  def joined(*hosts, status: "online")
    hosts.each { |host| @github.enrolled(FLEET, name: "#{host}-fleet", labels: ["fleet", "host-#{host}"], status: status) }
  end

  def listed(id, host:, verb: "apply", version: GENERATION, status: "queued", conclusion: nil, updated: nil)
    {
      "databaseId" => id, "url" => "#{RUNS}/#{id}", "status" => status, "conclusion" => conclusion,
      "displayTitle" => "fleet #{verb} #{host} #{version} 20261231T120000Z-e723", "updatedAt" => updated&.iso8601,
    }
  end

  # The forge's side of one host's dispatch: the run accepted and listed.
  def forge_runs(id, host:, verb: "apply", version: GENERATION)
    @gh.answers(["workflow", "run"], with: "").answers(["run", "list"], with: [listed(id, host: host, verb: verb, version: version)])
  end

  def dispatches
    @gh.calls.map(&:argv).select { |argv| argv.first(2) == ["workflow", "run"] }
  end

  def notes
    @ui.rows.select { |kind, _text, _depth| kind == :note }.map { |_kind, text, _depth| text }
  end

  test "traits: the runners channel, Pointed, any archive, one --wait flag setting the wait option" do
    Given
    publisher = self.publisher

    Expect
    publisher.to_s == "runners"
    PUBLISHER::CHANNEL == "runners"
    publisher.head_strategy == Dev::Lifecycle::HeadStrategy::Pointed
    publisher.takes.nil?
    publisher.flags.map { |flag| [flag.name, flag.option] } == [["--wait", "wait"]]
    publisher.flags.first.desc.include?("5m by default")
  end

  test "publish converges the groups at GitHub first, in order, then dispatches apply once per joined host and watches to green: the receipt names the hosts, the facts carry each run" do
    Given "two hosts joined (one offline — off, not gone), the group absent at the org; each run goes green on its second reading"
    joined("mac1")
    joined("mac2", status: "offline")
    forge_runs(41, host: "mac1")
    forge_runs(42, host: "mac2")
    @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1", status: "in_progress"))
      .answers(["run", "view", "42"], with: listed(42, host: "mac2", status: "queued"))
      .answers(["run", "view", "41"], with: listed(41, host: "mac1", status: "completed", conclusion: "success", updated: NOON + 20))
      .answers(["run", "view", "42"], with: listed(42, host: "mac2", status: "completed", conclusion: "success", updated: NOON + 25))

    When
    receipt = publisher.publish([released(plan_over("mac1", "mac2"))], channel: channel, track: TRACK, scratch: @root / "scratch")

    Then "the group created and its selection written before any dispatch"
    @github.writes.map(&:first) == [:create_group, :select, :select]
    @github.selected(ORG, "ai-flow") == ["d3mlabs/dev", "d3mlabs/plans"]
    @gh.calls.map(&:argv).index { |argv| argv.first == "workflow" } == 0
    dispatches == [
      ["workflow", "run", "dev-fleet.yml", "-R", FLEET, "-f", "host=mac1", "-f", "generation=2.4.0", "-f", "verb=apply", "-f", "asset=fleet-2.4.0.zip", "-f", "id=20261231T120000Z-e723"],
      ["workflow", "run", "dev-fleet.yml", "-R", FLEET, "-f", "host=mac2", "-f", "generation=2.4.0", "-f", "verb=apply", "-f", "asset=fleet-2.4.0.zip", "-f", "id=20261231T120000Z-e723"],
    ]
    # The watch slept once; the receipt is one line and its facts the
    # inventory (fleet, generation, pools) and the runs per host.
    @slept == [Dev::Fleet::HostRuns::POLL_INTERVAL_SECONDS]
    receipt.summary == "d3mlabs/fleet@2.4.0: applied on mac1, mac2"
    receipt.facts == {
      "fleet" => FLEET, "generation" => "2.4.0", "pools" => agent_pools_fact,
      "hosts" => {
        "mac1" => { "run" => 41, "url" => "#{RUNS}/41", "status" => "completed", "conclusion" => "success", "dispatched_at" => "2026-12-31T12:00:00Z" },
        "mac2" => { "run" => 42, "url" => "#{RUNS}/42", "status" => "completed", "conclusion" => "success", "dispatched_at" => "2026-12-31T12:00:00Z" },
      },
    }
    @ui.rows.include?([:frame, "group d3mlabs:ai-flow", 0])
    @ui.rows.include?([:spin, "Dispatching apply on mac1", 0])
    notes.include?("  #{RUNS}/41")
  end

  test "a host with no management slot is not joined: no dispatch for it, named with the remedy, and the deploy ends incomplete with what landed as the receipt" do
    Given "mac1 joined and green at once; mac2 never joined"
    joined("mac1")
    forge_runs(41, host: "mac1")
    @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1", status: "completed", conclusion: "success"))

    When
    publisher.publish([released(plan_over("mac1", "mac2"))], channel: channel, track: TRACK, scratch: @root / "scratch")

    Then
    error = raises Dev::Lifecycle::Publisher::IncompleteError
    error.message == "deploy runners did not reach every host of d3mlabs/fleet@2.4.0: not joined: mac2 — `dev runner join d3mlabs/fleet` on each"
    dispatches.length == 1
    notes.include?("{{x}} mac2: not joined — `dev runner join d3mlabs/fleet` on mac2")
    error.receipt.summary == "d3mlabs/fleet@2.4.0: applied on mac1; not joined: mac2 — `dev runner join d3mlabs/fleet` on each"
    error.receipt.facts.fetch("hosts").fetch("mac2") == { "joined" => false }
    error.receipt.facts.fetch("hosts").fetch("mac1").fetch("run") == 41
  end

  test "--wait: a job not started by the window's end leaves the deploy incomplete naming the host pending since the dispatch; a failed run names its page" do
    Given "mac1's run stays queued for a two-minute window; mac2's fails"
    joined("mac1", "mac2")
    forge_runs(41, host: "mac1")
    forge_runs(42, host: "mac2")
    9.times { @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1")) }
    @gh.answers(["run", "view", "42"], with: listed(42, host: "mac2", status: "completed", conclusion: "failure"))

    When
    publisher.publish([released(plan_over("mac1", "mac2"))], channel: channel(options: { "wait" => "2m" }), track: TRACK, scratch: @root / "scratch")

    Then
    error = raises Dev::Lifecycle::Publisher::IncompleteError
    error.message == "deploy runners did not reach every host of d3mlabs/fleet@2.4.0: pending on mac1 (since 2026-12-31 12:00 UTC) — " \
      "each applies when it is on; failed on mac2 (#{RUNS}/42)"
    @now == NOON + 120
    error.receipt.facts.fetch("hosts").fetch("mac1").fetch("status") == "queued"
    error.receipt.facts.fetch("hosts").fetch("mac2").fetch("conclusion") == "failure"
  end

  test "--wait 2h sits through a drain: the window is the channel's option, read as a span" do
    Given "one host whose run goes green only after an hour and a half"
    joined("mac1")
    forge_runs(41, host: "mac1")
    readings = (90 * 60 / Dev::Fleet::HostRuns::POLL_INTERVAL_SECONDS)
    readings.times { @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1", status: "in_progress")) }
    @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1", status: "completed", conclusion: "success"))

    When
    receipt = publisher.publish([released(plan_over("mac1"))], channel: channel(options: { "wait" => "2h" }), track: TRACK, scratch: @root / "scratch")

    Then
    receipt.summary == "d3mlabs/fleet@2.4.0: applied on mac1"
    @now == NOON + (90 * 60)
  end

  test "--release V deploys the older release's plan: its generation and its asset name ride the dispatch" do
    Given
    joined("mac1")
    forge_runs(41, host: "mac1", version: "2.3.0")
    @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1", version: "2.3.0", status: "completed", conclusion: "success"))

    When
    receipt = publisher.publish([released(plan_over("mac1", version: "2.3.0"))], channel: channel, track: TRACK, scratch: @root / "scratch")

    Then
    dispatches.first.include?("generation=2.3.0") && dispatches.first.include?("asset=fleet-2.3.0.zip")
    receipt.summary == "d3mlabs/fleet@2.3.0: applied on mac1"
    receipt.facts.fetch("generation") == "2.3.0"
  end

  test "preview (--dry-run) writes nothing at GitHub — the group diff is printed — dispatches plan to each joined host, names the unjoined, and echoes each host's frame from its run" do
    Given "the group drifted; mac1 joined, mac2 not; mac1's plan run completes with a frame in its log"
    @github.holding_group(ORG, name: "ai-flow", workflows: [AGENT_PIN], repos: ["d3mlabs/dev"])
    joined("mac1")
    forge_runs(41, host: "mac1", verb: "plan")
    @gh.answers(["run", "view", "41", "-R", FLEET, "--json"], with: listed(41, host: "mac1", verb: "plan", status: "completed", conclusion: "success"))
    @gh.answers(["run", "view", "41", "-R", FLEET, "--log"],
      with: "fleet\tDownload the plan\t2026-12-31T12:00:01.0000000Z fetched\nfleet\tdev runner\t2026-12-31T12:00:02.0000000Z d3mlabs/fleet@2.4.0 on mac1\n" \
            "fleet\tdev runner\t2026-12-31T12:00:03.0000000Z   ✓ d3mlabs:ai-flow:agent as declared\n")

    When
    lines = publisher.preview([released(plan_over("mac1", "mac2"))], channel: channel, track: TRACK)

    Then
    @github.writes == []
    dispatches == [["workflow", "run", "dev-fleet.yml", "-R", FLEET, "-f", "host=mac1", "-f", "generation=2.4.0", "-f", "verb=plan", "-f", "asset=fleet-2.4.0.zip", "-f", "id=20261231T120000Z-e723"]]
    lines == [
      "{{x}} group d3mlabs:ai-flow: selection lacks d3mlabs/plans — the deployer's: `dev deploy runners` at d3mlabs/fleet",
      "{{x}} mac2: not joined — `dev runner join d3mlabs/fleet` on mac2",
      "mac1: #{RUNS}/41",
      "  d3mlabs/fleet@2.4.0 on mac1",
      "    ✓ d3mlabs:ai-flow:agent as declared",
    ]
  end

  test "a preview whose run has not completed by the window's end shows the host pending, with no frame to echo" do
    Given
    @github.holding_group(ORG, name: "ai-flow", workflows: [AGENT_PIN], repos: ["d3mlabs/dev", "d3mlabs/plans"])
    joined("mac1")
    forge_runs(41, host: "mac1", verb: "plan")
    5.times { @gh.answers(["run", "view", "41"], with: listed(41, host: "mac1", verb: "plan")) }

    When
    lines = publisher.preview([released(plan_over("mac1"))], channel: channel(options: { "wait" => "1m" }), track: TRACK)

    Then
    lines == ["{{v}} group d3mlabs:ai-flow as declared", "{{?}} mac1: pending since 2026-12-31 12:00 UTC — applies when it is on (#{RUNS}/41)"]
  end

  test "a working artifact from the store is refused naming the release path: each host downloads the plan from the fleet repo's release" do
    When
    publisher.publish([from_store(plan_over("mac1"))], channel: channel, track: Dev::Lifecycle::Track::Testing, scratch: @root / "scratch")

    Then
    error = raises PUBLISHER::UnreleasedPlanError
    error.message.include?("from the store (the testing track)")
    error.message.include?("`dev release <version>`, then `dev deploy runners --release <version>`")
    @github.writes == [] && @gh.calls == []
  end

  test "a channel accepting #{what} is refused: a fleet's deploy ships one plan" do
    Given
    shipments = Array.new(count) { |index| released(plan_over("mac1", version: "2.#{index}.0")) }

    When
    publisher.preview(shipments, channel: channel, track: TRACK)

    Then
    error = raises PUBLISHER::OneArchiveError
    error.message.include?("accepted #{count} builds")

    Where
    what         | count
    "no build"   | 0
    "two builds" | 2
  end

  test "an option the publisher does not read is refused naming it and the vocabulary, before GitHub is asked" do
    When
    publisher.preview([released(plan_over("mac1"))], channel: channel(options: { "timeout" => "5m" }), track: TRACK)

    Then
    error = raises PUBLISHER::UnknownOptionError
    error.message.include?("\"timeout\"") && error.message.include?("(it reads: wait)")
    @gh.calls == []
  end

  test "a wait spelled wrong is the window's refusal" do
    When
    publisher.preview([released(plan_over("mac1"))], channel: channel(options: { "wait" => "soon" }), track: TRACK)

    Then
    raises Dev::Fleet::WaitWindow::MalformedWaitError
    @gh.calls == []
  end

  test "a group GitHub refuses to write ends the deploy before any dispatch, as the registry's error" do
    Given
    joined("mac1")
    @github.refusing(:create_group!, Dev::RunnerRegistry::AmendError, "HTTP 403: admin:org needed")

    When
    publisher.publish([released(plan_over("mac1"))], channel: channel, track: TRACK, scratch: @root / "scratch")

    Then
    raises Dev::RunnerRegistry::AmendError
    dispatches == []
  end

  test "status reads the record's hosts back: a completed run as recorded, a pending one re-read at the fleet repo, an unjoined host with the remedy; a record without facts reads as nothing" do
    Given "mac1 applied; mac2 was pending when recorded and has since gone green; mac3 had not joined"
    facts = {
      "fleet" => FLEET, "generation" => "2.4.0",
      "hosts" => {
        "mac1" => { "run" => 41, "url" => "#{RUNS}/41", "status" => "completed", "conclusion" => "success", "dispatched_at" => "2026-12-31T12:00:00Z" },
        "mac2" => { "run" => 42, "url" => "#{RUNS}/42", "status" => "queued", "conclusion" => nil, "dispatched_at" => "2026-12-31T12:00:00Z" },
        "mac4" => { "run" => 44, "url" => "#{RUNS}/44", "status" => "queued", "conclusion" => nil, "dispatched_at" => "2026-12-31T12:00:00Z" },
        "mac3" => { "joined" => false },
      },
    }
    @gh.answers(["run", "view", "42"], with: listed(42, host: "mac2", status: "completed", conclusion: "success", updated: NOON + 3600))
      .answers(["run", "view", "44"], with: listed(44, host: "mac4", status: "completed", conclusion: "failure"))

    When
    lines = publisher.status(deployment(facts))
    bare = publisher.status(deployment({}))

    Then
    lines == [
      "✓ mac1: applied at 2.4.0 (2026-12-31 12:00 UTC)",
      "✓ mac2: applied at 2.4.0 (2026-12-31 13:00 UTC)",
      "✗ mac4: failed (failure) — #{RUNS}/44",
      "✗ mac3: not joined — `dev runner join d3mlabs/fleet` on mac3",
    ]
    bare == []
    @gh.calls.map(&:argv) == [["run", "view", "42", "-R", FLEET, "--json", Dev::Lifecycle::WorkflowRuns::FIELDS], ["run", "view", "44", "-R", FLEET, "--json", Dev::Lifecycle::WorkflowRuns::FIELDS]]
  end

  test "a status whose pending run is still pending says since when" do
    Given
    facts = {
      "fleet" => FLEET, "generation" => "2.4.0",
      "hosts" => { "mac2" => { "run" => 42, "url" => "#{RUNS}/42", "status" => "queued", "conclusion" => nil, "dispatched_at" => "2026-12-31T12:00:00Z" } },
    }
    @gh.answers(["run", "view", "42"], with: listed(42, host: "mac2"))

    Expect
    publisher.status(deployment(facts)) == ["… mac2: pending since 2026-12-31 12:00 UTC — applies when it is on (#{RUNS}/42)"]
  end

  test "the production publisher builds over the real registry and gh from the project root alone, asking nothing until it publishes" do
    Expect
    PUBLISHER.new(project_root: @root, ui: @ui).flags.map(&:name) == ["--wait"]
  end

  def deployment(facts)
    record = Dev::Lifecycle::DeploymentRecord.new(
      channel: "runners", ref: "v2.4.0", track: TRACK, state: Dev::Lifecycle::DeploymentState::Success, description: "applied", builds: [], facts: facts,
    )
    Dev::Lifecycle::Deployment.new(record:, id: 7, created_at: NOON, url: "https://api.github.com/repos/d3mlabs/fleet/deployments/7")
  end
end

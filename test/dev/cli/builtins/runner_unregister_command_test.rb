# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/runner_unregister_command"
require "dev/runner_discovery"
require "dev/runner_teardown"
require "dev/runner_user"
require "dev/slot_registration"
require "fileutils"
require "json"
require "stringio"
require "dev/ui"
require "support/answering_ui"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerUnregisterCommandTest < Minitest::Test
  include SorbetHelper

  test "traits: a visible Environment leaf that never stamps" do
    Given "the builtin"
    home = Dir.mktmpdir("operator-home-")
    command = build_harness(home: home).command

    Expect
    command.hidden? == false
    command.category == Dev::Cli::Command::Category::Environment
    command.stamps? == false
    command.desc == "Remove this host's runner enrollments under a family id — one family, one slot, or everything at a scope — each slot's _work tree with it"
    command.synopsis == "[<id>|<dir>]"
    command.positionals.map(&:placeholder) == ["<id>", "<dir>"]
    command.flags.map(&:name) == ["--yes"]
    command.flags.none? { |flag| flag.desc.empty? }

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "unregister <family id> resolves, asks naming the slot id, runner, dir and service, and tears down on yes" do
    Given "one enrollment with a service, and an operator who says yes"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(dir, ".service"), "unit\n")
    harness = build_harness(home: home, answer: true)

    When "unregistering by the family's id — the frame's title"
    harness.command.call(args: parsed_args(harness.command, ["JPDuchesne/snappy:build-host"]), context: harness.context)

    Then "the one question, defaulting to no, then the one enrollment torn down"
    harness.ui.questions == [AnsweringUi::Question.new(text: "Unregister JPDuchesne/snappy:build-host:1 — JPSFF (~/actions-runner, service installed)?", default: false)]
    harness.torn_down.map(&:dir) == [dir]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a declined confirmation changes nothing and says so" do
    Given "an enrollment and an operator who says no"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    harness = build_harness(home: home, answer: false)

    When "unregistering by scope"
    harness.command.call(args: parsed_args(harness.command, ["JPDuchesne/snappy"]), context: harness.context)

    Then
    harness.ui.asked == ["Unregister JPDuchesne/snappy:build-host:1 — JPSFF (~/actions-runner-snappy, no service)?"]
    harness.torn_down == []
    harness.out.string.include?("nothing changed")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "--yes skips the question; a dir names one slot for a dir nothing names" do
    Given "an enrollment and no terminal"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    harness = build_harness(home: home, answer: nil)

    When "unregistering by ~-dir with --yes"
    harness.command.call(args: parsed_args(harness.command, ["--yes", "~/actions-runner-snappy"]), context: harness.context)

    Then
    harness.ui.asked.empty?
    harness.torn_down.map(&:dir) == [dir]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "no argument lists this host's slots under their ids, by scope, and asks which — the picked one is then unregistered as if named (dev#623)" do
    Given "the Mac: two org agent slots in dirs named from history, and cellbound-3d's own; the operator picks the org, then says yes"
    home = Dir.mktmpdir("operator-home-")
    org_one = write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "mac-agent", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    org_two = write_runner(home, "actions-runner-cellbound3d-2", scope: "d3mlabs", name: "mac-agent-2", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    File.write(File.join(org_two, ".service"), "unit\n")
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs/cellbound-3d", name: "mac-agent", role: "agent")
    harness = build_harness(home: home, answer: true, pick: "d3mlabs")

    When "unregistering with no reference"
    harness.command.call(args: parsed_args(harness.command, []), context: harness.context)

    Then "the listing is by scope then family in discovery order, each slot under its id; the choice offers every id and prefix — what Tab completes — and the pick resolves like the argument would"
    harness.out.string.start_with?(<<~TEXT)
      This host's enrollments:
        d3mlabs/cellbound-3d
          d3mlabs/cellbound-3d:agent — 1 slot
            d3mlabs/cellbound-3d:agent:1  mac-agent (~/actions-runner-ai-ask, no service)
        d3mlabs
          d3mlabs:ai-flow:agent — 2 slots
            d3mlabs:ai-flow:agent:1  mac-agent (~/actions-runner-cellbound3d, no service)
            d3mlabs:ai-flow:agent:2  mac-agent-2 (~/actions-runner-cellbound3d-2, service installed)
    TEXT
    harness.ui.choices == [AnsweringUi::Choice.new(
      text: "Unregister which id?",
      options: [
        "d3mlabs/cellbound-3d", "d3mlabs/cellbound-3d:agent", "d3mlabs/cellbound-3d:agent:1",
        "d3mlabs", "d3mlabs:ai-flow", "d3mlabs:ai-flow:agent", "d3mlabs:ai-flow:agent:1", "d3mlabs:ai-flow:agent:2",
      ],
    )]
    harness.ui.asked == ["Unregister all 2?"]
    harness.torn_down.map(&:dir) == [org_one, org_two]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "no argument and no terminal to ask at: nothing changed, the refusal names the families to pick from" do
    Given "two families and no terminal"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-ai", scope: "JPDuchesne", name: "JPSFF-agent", pool: "ai-flow", role: "JPDuchesne/ai-flow:agent")
    harness = build_harness(home: home, pick: nil)

    When
    harness.command.call(args: parsed_args(harness.command, []), context: harness.context)

    Then
    error = raises Dev::Cli::Builtins::RunnerUnregisterCommand::UnnamedEnrollmentError
    error.message == "nothing changed: no terminal to ask at — name the enrollment: `dev runner unregister <id>` or `<dir>` " \
                     "(this host holds JPDuchesne:ai-flow:agent: 1 slot, JPDuchesne/snappy:build-host: 1 slot)"
    harness.torn_down == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "--yes with no argument refuses as ambiguous before listing or asking anything — a bare yes names nothing to be sure of" do
    Given "two families and an operator who would say yes to anything"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-ai", scope: "JPDuchesne", name: "JPSFF-agent", pool: "ai-flow", role: "JPDuchesne/ai-flow:agent")
    harness = build_harness(home: home, answer: true, pick: "JPDuchesne")

    When
    harness.command.call(args: parsed_args(harness.command, ["--yes"]), context: harness.context)

    Then
    error = raises Dev::Cli::Builtins::RunnerUnregisterCommand::UnnamedEnrollmentError
    error.message == "nothing changed: --yes with no enrollment named — name the enrollment: `dev runner unregister <id>` or `<dir>` " \
                     "(this host holds JPDuchesne:ai-flow:agent: 1 slot, JPDuchesne/snappy:build-host: 1 slot)"
    harness.ui.choices.empty?
    harness.out.string.empty?
    harness.torn_down == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "no argument on a host with nothing enrolled: nothing to list, nothing to ask" do
    Given "an empty home"
    home = Dir.mktmpdir("operator-home-")
    harness = build_harness(home: home, pick: "anything")

    When
    harness.command.call(args: parsed_args(harness.command, []), context: harness.context)

    Then
    raises Dev::Cli::Builtins::RunnerUnregisterCommand::NothingEnrolledError
    harness.ui.choices.empty?

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a family of several slots is unregistered whole by its id: the slots listed under their ids, one question, every slot torn down in slot order (dev#470)" do
    Given "three slots at the org, discovered out of slot order, and an operator who says yes"
    home = Dir.mktmpdir("operator-home-")
    three = write_runner(home, "actions-runner-ai-ask-3", scope: "d3mlabs", name: "mac1-3", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    one = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    File.write(File.join(two, ".service"), "unit\n")
    harness = build_harness(home: home, answer: true)

    When "unregistering by the family id"
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs:ai-flow:agent"]), context: harness.context)

    Then
    harness.ui.asked == ["Unregister all 3?"]
    harness.torn_down.map(&:dir) == [one, two, three]
    harness.out.string.include?("3 slots on this host match d3mlabs:ai-flow:agent:")
    harness.out.string.include?("  d3mlabs:ai-flow:agent:1  mac1 (~/actions-runner-ai-ask, no service)")
    harness.out.string.include?("  d3mlabs:ai-flow:agent:2  mac1-2 (~/actions-runner-ai-ask-2, service installed)")
    harness.out.string.include?("  d3mlabs:ai-flow:agent:3  mac1-3 (~/actions-runner-ai-ask-3, no service)")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a prefix takes every family under it: the org's agent pool and its orchestrator together; the group prefix, one of them" do
    Given "an agent family and an orchestrator family at the org"
    home = Dir.mktmpdir("operator-home-")
    agent = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "mac1-agent", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    orchestrator = write_runner(home, "actions-runner-orch", scope: "d3mlabs", name: "mac1-orchestrator", pool: "ai-orchestrator", role: "d3mlabs/ai-flow:orchestrator")
    harness = build_harness(home: home, answer: true)

    When "the org, then the orchestrator's group"
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs"]), context: harness.context)
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs:ai-orchestrator"]), context: harness.context)

    Then
    harness.ui.asked == ["Unregister all 2?", "Unregister d3mlabs:ai-orchestrator:orchestrator:1 — mac1-orchestrator (~/actions-runner-orch, no service)?"]
    harness.torn_down.map(&:dir) == [agent, orchestrator, orchestrator]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a slot id takes that slot alone" do
    Given "two slots"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    harness = build_harness(home: home, answer: false)

    When "declining the family, then naming slot 2 with --yes"
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs:ai-flow:agent"]), context: harness.context)
    harness.command.call(args: parsed_args(harness.command, ["--yes", "d3mlabs:ai-flow:agent:2"]), context: harness.context)

    Then
    harness.ui.asked == ["Unregister all 2?"]
    harness.torn_down.map(&:dir) == [two]
    harness.out.string.include?("nothing changed")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "discovery's resolution errors surface as they are — #{what}" do
    Given "two dirs enrolled under one name"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    harness = build_harness(home: home)

    When
    harness.command.call(args: parsed_args(harness.command, ["--yes", reference]), context: projectless_context)

    Then
    raises error
    harness.torn_down == []

    Cleanup
    FileUtils.rm_rf(home)

    Where
    what                                        | reference                          | error
    "a slot id two dirs answer to"              | "JPDuchesne/snappy:build-host:1"   | Dev::RunnerDiscovery::AmbiguousEnrollmentError
    "an id nothing here matches"                | "d3mlabs:ai-flow:agent"            | Dev::RunnerDiscovery::NoSuchEnrollmentError
    "a reference that is neither dir nor id"    | "JPDuchesne/snappy:build-host:one" | Dev::RunnerFamily::Id::MalformedIdError
  end

  # --- the runner user's home (dev#1068) -----------------------------------

  test "under the Linux host rule the runner user's home is scanned too: a host whose slots all live there is not 'nothing enrolled'" do
    Given "an enrollment under the runner user's home alone, the operator's home empty"
    operator_home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    dir = write_runner(runner_home, "actions-runner-ai-ask", scope: "d3mlabs", name: "JPSFF-ai-ask", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    harness = build_harness(home: operator_home, runner_home: runner_home, answer: true)

    When "unregistering by id, and completing"
    harness.command.call(args: parsed_args(harness.command, ["d3mlabs:ai-flow:agent"]), context: harness.context)
    candidates = harness.command.completions([])

    Then "the slot is found, asked about by its id with its absolute dir, torn down; the completions see it too"
    harness.ui.asked == ["Unregister d3mlabs:ai-flow:agent:1 — JPSFF-ai-ask (#{dir}, no service)?"]
    harness.torn_down.map(&:dir) == [dir]
    candidates == ["d3mlabs", "d3mlabs:ai-flow", "d3mlabs:ai-flow:agent", "d3mlabs:ai-flow:agent:1"]

    Cleanup
    FileUtils.rm_rf([operator_home, runner_home])
  end

  test "the bare form lists the runner user's slots too, and a yes there resolves against the same scan" do
    Given
    operator_home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    dir = write_runner(runner_home, "actions-runner-ai-ask", scope: "d3mlabs", name: "JPSFF-ai-ask", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    harness = build_harness(home: operator_home, runner_home: runner_home, answer: true, pick: "d3mlabs:ai-flow:agent")

    When
    harness.command.call(args: parsed_args(harness.command, []), context: harness.context)

    Then
    harness.out.string.include?("d3mlabs:ai-flow:agent:1  JPSFF-ai-ask (#{dir}, no service)")
    harness.torn_down.map(&:dir) == [dir]

    Cleanup
    FileUtils.rm_rf([operator_home, runner_home])
  end

  # --- completion ---------------------------------------------------------

  test "completions offer every id and prefix this host's slots answer to — discovery's order, each once, narrowing org → group → role → slot" do
    Given "a repo family of two dirs, a repo build host, and an org family of two slots"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "JPSFF-agent", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    write_runner(home, "actions-runner-agent-2", scope: "d3mlabs", name: "JPSFF-agent-2", pool: "ai-flow", role: "d3mlabs/ai-flow:agent")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "JPSFF", role: "agent")
    harness = build_harness(home: home)

    When "completing the first argument"
    candidates = harness.command.completions([])

    Then "as discovered — not alphabetical; a prefix two slots share appears once"
    candidates == [
      "JPDuchesne/snappy", "JPDuchesne/snappy:build-host", "JPDuchesne/snappy:build-host:1",
      "d3mlabs", "d3mlabs:ai-flow", "d3mlabs:ai-flow:agent", "d3mlabs:ai-flow:agent:1", "d3mlabs:ai-flow:agent:2",
      "d3mlabs/cellbound-3d", "d3mlabs/cellbound-3d:agent", "d3mlabs/cellbound-3d:agent:1",
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "completions offer nothing once an enrollment is named, and ignore flags typed before it" do
    Given "one enrollment"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    harness = build_harness(home: home)

    Expect "flags do not count as the positional; a positional ends the offer"
    harness.command.completions(["--yes"]) == ["JPDuchesne/snappy", "JPDuchesne/snappy:build-host", "JPDuchesne/snappy:build-host:1"]
    harness.command.completions(["JPDuchesne/snappy"]) == []
    harness.command.completions(["--yes", "~/actions-runner-snappy"]) == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "completions on a host with no enrollments are empty" do
    Given "an empty home"
    home = Dir.mktmpdir("operator-home-")
    harness = build_harness(home: home)

    Expect
    harness.command.completions([]) == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "the default wiring is discovery over this user's home widened by the host rule, and nothing else — unregister never asks gh" do
    Given "a bare unregister with every default, discovery over an empty home, the host rule intercepted at its platform seam"
    empty_home = Dir.mktmpdir("operator-home-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)
    context = projectless_context

    When "running with no reference"
    command = Dev::Cli::Builtins::RunnerUnregisterCommand.new
    command.call(args: no_args, context: context)

    Then "the host rule is asked through the context's Ui and names no runner user (a Mac); the empty host has nothing to pick from"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: context.ui) >> nil
    raises Dev::Cli::Builtins::RunnerUnregisterCommand::NothingEnrolledError

    Cleanup
    FileUtils.rm_rf(empty_home)
  end

  private

  Harness = Struct.new(:command, :torn_down, :ui, :out, keyword_init: true) do
    # The projectless context the command runs in, carrying the answering Ui.
    def context
      Dev::Cli::ExecutionContext.new(ui: ui)
    end
  end

  # A command whose resolution is real (tempdir discovery) and whose
  # teardown! only records — the CLI steps have their own tests. The Ui
  # answers every question as `answer` says and every choice as `pick`
  # says (nil: no terminal). With `runner_home`, the host rule names a
  # runner user living there; without, there is no rule (a Mac).
  def build_harness(home:, runner_home: nil, answer: nil, pick: nil)
    torn_down = []
    discovery = Dev::RunnerDiscovery.new(home: home)
    teardown = Dev::RunnerTeardown.new(executor: nil)
    teardown.define_singleton_method(:teardown!) { |enrollment, ui:| torn_down << enrollment }
    out = StringIO.new
    runner_user = runner_home && Dev::RunnerUser.new(
      name: "runner", home_of: ->(_user) { runner_home }, brew: nil, path: "/usr/bin", tap: nil, operator: "human", ui: Dev::NoUi.new(out: out),
    )
    command = Dev::Cli::Builtins::RunnerUnregisterCommand.new(
      teardown: teardown, discovery: discovery, runner_user_factory: ->(_ui) { runner_user }, out: out,
    )
    Harness.new(command: command, torn_down: torn_down, ui: AnsweringUi.new(out: out, answer: answer, pick: pick), out: out)
  end

  # A .runner record the way config.sh writes it (UTF-8 BOM + JSON), and
  # when `role` is given the registration record register keeps beside it.
  def write_runner(home, dir_name, scope:, name:, pool: nil, role: nil)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => 1, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    if role
      registration = Dev::SlotRegistration.new(
        checkout: nil, repo: scope.include?("/") ? scope : "#{scope}/ai-flow", org: !scope.include?("/"), role: role,
        repo_given: false, confined_as: nil, dev_version: "0.9.45",
      )
      File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
    end
    dir
  end

  def projectless_context
    Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui))
  end
end

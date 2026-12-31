# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/plan_build_command"
require "dev/cli/builtins/plan_build_driver_command"
require "dev/cli/builtins/plan_build_node_command"
require "dev/cli/builtins/plan_drive_command"
require "dev/cli/builtins/plan_graph_command"
require "dev/cli/builtins/plan_hold_command"
require "dev/cli/builtins/plan_hook_after_edit_command"
require "dev/cli/builtins/plan_init_command"
require "dev/cli/builtins/plan_link_command"
require "dev/cli/builtins/plan_new_command"
require "dev/cli/builtins/plan_open_command"
require "dev/cli/builtins/plan_pull_command"
require "dev/cli/builtins/plan_push_command"
require "dev/cli/builtins/plan_resume_command"
require "dev/cli/builtins/plan_rework_command"
require "dev/cli/builtins/plan_split_command"
require "dev/cli/builtins/plan_status_command"
require "dev/cli/builtins/plan_stop_command"
require "dev/cli/builtins/plan_watch_command"
require "fileutils"
require "stringio"
require "support/recording_ui"
require "tmpdir"

# The `plan` verbs share PlanVerbCommand's shape (per-call accessor, host
# refresh first, then the verb), so one Where-driven file covers them: each
# row is a leaf, the accessor verb it forwards to, and the argv shape.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::PlanCommandsTest < Minitest::Test
  include SorbetHelper

  LEAVES = {
    new: Dev::Cli::Builtins::PlanNewCommand,
    link: Dev::Cli::Builtins::PlanLinkCommand,
    pull: Dev::Cli::Builtins::PlanPullCommand,
    push: Dev::Cli::Builtins::PlanPushCommand,
    status: Dev::Cli::Builtins::PlanStatusCommand,
    graph: Dev::Cli::Builtins::PlanGraphCommand,
    split: Dev::Cli::Builtins::PlanSplitCommand,
    build: Dev::Cli::Builtins::PlanBuildCommand,
    build_node: Dev::Cli::Builtins::PlanBuildNodeCommand,
    drive: Dev::Cli::Builtins::PlanDriveCommand,
    open: Dev::Cli::Builtins::PlanOpenCommand,
    hold: Dev::Cli::Builtins::PlanHoldCommand,
    resume: Dev::Cli::Builtins::PlanResumeCommand,
    rework: Dev::Cli::Builtins::PlanReworkCommand,
    apply_workflows: Dev::Cli::Builtins::PlanApplyWorkflowsCommand,
    init: Dev::Cli::Builtins::PlanInitCommand,
    watch: Dev::Cli::Builtins::PlanWatchCommand,
    stop: Dev::Cli::Builtins::PlanStopCommand,
    hook: Dev::Cli::Builtins::PlanHookAfterEditCommand,
  }.freeze

  test "#{klass} traits: staleness-exempt (headless Cursor hooks), never stamps, workflow, hidden: #{hidden}" do
    Given "the builtin"
    command = klass.new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })

    Expect "the declarative traits"
    command.staleness_exempt? == true
    command.stamps? == false
    command.category == Dev::Cli::Command::Category::Workflow
    command.hidden? == hidden
    !command.desc.empty?

    Where
    klass          | hidden
    LEAVES[:new]   | false
    LEAVES[:link]  | false
    LEAVES[:pull]  | false
    LEAVES[:push]  | false
    LEAVES[:status] | false
    LEAVES[:graph] | false
    LEAVES[:split] | false
    LEAVES[:build] | false
    LEAVES[:build_node] | false
    LEAVES[:drive] | true
    LEAVES[:open] | false
    LEAVES[:hold] | false
    LEAVES[:resume] | false
    LEAVES[:rework] | false
    LEAVES[:apply_workflows] | false
    LEAVES[:init]  | false
    LEAVES[:watch] | false
    LEAVES[:stop]  | false
    LEAVES[:hook]  | true
  end

  test "drive is hidden from the listing but answers --help with the argv shape the watcher spawns it with (dev#1161; plans#139)" do
    Given "the hidden builtin and the usage printer"
    command = LEAVES[:drive].new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })
    out = StringIO.new

    When
    Dev::Cli::UsagePrinter.new.print_node(path: ["plan", "drive"], command: command, out: out)

    Then
    out.string.lines.first == "Usage: dev plan drive <ref> --record <dispatch id> [--dispatched] [--reach] [--dry] [--jobs N] [--watch] [--model <id>] [--paused] [--attended]\n"
    out.string.include?("\nArguments:\n  <ref>  the plan, sub-plan or leaf the driver builds, as `build` took it\n")
  end

  # plans#139 retired the sub-plan driver and renamed the local driver's
  # verb to `drive`; the old spelling stays one release as an alias that
  # parses what it did and drives nothing (one-release-alias).
  test "build-driver is the deprecated alias: hidden, staleness-exempt, parsing its old flags, saying the replacement on stderr and driving nothing — #{args.inspect}" do
    Given "the alias over a stderr of its own"
    err = StringIO.new
    command = Dev::Cli::Builtins::PlanBuildDriverCommand.new(err: err)
    out = StringIO.new

    When
    command.call(args: parsed_args(command, args), context: build_context)
    Dev::Cli::UsagePrinter.new.print_node(path: ["plan", "build-driver"], command: command, out: out)

    Then
    command.hidden?
    command.staleness_exempt?
    command.category == Dev::Cli::Command::Category::Workflow
    command.desc.start_with?("Deprecated:")
    command.flags.map(&:name) == LEAVES[:drive].new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) }).flags.map(&:name)
    err.string == "#{Dev::Cli::Builtins::PlanBuildDriverCommand::DEPRECATION}\n"
    err.string.include?("`dev plan drive`")
    err.string.include?("a sub-plan is derived from its nodes and never started")
    out.string.lines.first == "Usage: dev plan build-driver <ref> --record <dispatch id> [--dispatched] [--reach] [--dry] [--jobs N] [--watch] [--model <id>] [--paused] [--attended]\n"

    Where
    args                                                                               | _
    []                                                                                 | 0
    ["104", "--record", "20261223T100000Z-ab12"]                                       | 0
    ["plans#104", "--record", "20261223T100000Z-ab12", "--dispatched", "--jobs", "3"] | 0
  end

  test "#{klass} refreshes the host, then forwards #{args.inspect} to #{verb} as #{positional.inspect} #{options.inspect}" do
    Given "an accessor expecting the refresh then the verb, behind a factory recording the ui it was handed"
    ui = RecordingUi.new
    accessor = typed_mock(Dev::Plan::Accessor)
    sequence = sequence("plan verb")
    # call order: PlanVerbCommand's one job is running the host refresh before the verb, so the verb sees the links and artifacts it installs
    accessor.expects(:refresh_host).once.in_sequence(sequence)
    accessor.expects(verb).with(*positional, **options).once.in_sequence(sequence)
    factory_uis = []
    command = klass.new(accessor_factory: lambda { |factory_ui|
      factory_uis << factory_ui
      accessor
    }, glyph_probe: -> { nil })

    When "calling the leaf in a projectless context"
    command.call(args: parsed_args(command, args), context: build_context(ui))

    Then "the factory was consulted once, with the context's ui — the accessor speaks through the seam"
    factory_uis == [ui]

    Where
    klass           | verb      | args                   | positional    | options
    LEAVES[:new]    | :new_plan | ["A title", "--blank"] | ["A title"]   | { blank: true, org: false, repo: nil, parent: nil, blocked_by: [] }
    LEAVES[:new]    | :new_plan | ["A title", "--org"]   | ["A title"]   | { blank: false, org: true, repo: nil, parent: nil, blocked_by: [] }
    LEAVES[:new]    | :new_plan | ["A title", "--repo", "ai-flow", "--parent", "plans#104"] | ["A title"] | { blank: false, org: false, repo: "ai-flow", parent: "plans#104", blocked_by: [] }
    LEAVES[:new]    | :new_plan | ["A title", "--parent", "176", "--blocked-by", "189", "--blocked-by", "o/r#1"] | ["A title"] | { blank: false, org: false, repo: nil, parent: "176", blocked_by: ["189", "o/r#1"] }
    LEAVES[:link]   | :link     | ["12", "x.plan.md"]    | ["12"]        | { file: "x.plan.md", org: false, repo: nil, parent: nil, blocked_by: [] }
    LEAVES[:link]   | :link     | ["x.plan.md", "--org"] | ["x.plan.md"] | { file: nil, org: true, repo: nil, parent: nil, blocked_by: [] }
    LEAVES[:link]   | :link     | ["ai-flow#268", "x.plan.md"] | ["ai-flow#268"] | { file: "x.plan.md", org: false, repo: nil, parent: nil, blocked_by: [] }
    LEAVES[:link]   | :link     | ["x.plan.md", "--repo", "d3mlabs/ai-flow"] | ["x.plan.md"] | { file: nil, org: false, repo: "d3mlabs/ai-flow", parent: nil, blocked_by: [] }
    LEAVES[:link]   | :link     | ["x.plan.md", "--parent", "176"] | ["x.plan.md"] | { file: nil, org: false, repo: nil, parent: "176", blocked_by: [] }
    LEAVES[:pull]   | :pull     | ["12", "--merge"]      | ["12"]        | { merge: true, org: false }
    LEAVES[:pull]   | :pull     | ["104", "--org"]       | ["104"]       | { merge: false, org: true }
    LEAVES[:pull]   | :pull     | ["ai-flow#268"]        | ["ai-flow#268"] | { merge: false, org: false }
    LEAVES[:push]   | :push     | ["--org"]              | [nil]         | { org: true, force: false }
    LEAVES[:push]   | :push     | ["7"]                  | ["7"]         | { org: false, force: false }
    LEAVES[:push]   | :push     | ["https://github.com/d3mlabs/ai-flow/issues/268"] | ["https://github.com/d3mlabs/ai-flow/issues/268"] | { org: false, force: false }
    LEAVES[:push]   | :push     | ["7", "--force"]       | ["7"]         | { org: false, force: true }
    LEAVES[:status] | :status   | []                     | []            | {}
    LEAVES[:graph]  | :graph    | ["106"]                | ["106"]       | { reach: false, json: false, check: false, deep: false, org: false }
    LEAVES[:graph]  | :graph    | ["ai-flow#253", "--reach", "--json"] | ["ai-flow#253"] | { reach: true, json: true, check: false, deep: false, org: false }
    LEAVES[:graph]  | :graph    | ["104", "--check", "--deep"] | ["104"] | { reach: false, json: false, check: true, deep: true, org: false }
    LEAVES[:graph]  | :graph    | ["--org"] | [nil] | { reach: false, json: false, check: false, deep: false, org: true }
    LEAVES[:split]  | :split    | ["104"] | ["104"] | { apply: false, model: nil }
    LEAVES[:split]  | :split    | ["plans#104", "--apply", "--model", "acme-mini"] | ["plans#104"] | { apply: true, model: "acme-mini" }
    LEAVES[:build_node] | :build_node | ["104", "1075"] | ["104", "1075"] | { model: nil, local: false, rework: false }
    LEAVES[:build_node] | :build_node | ["plans#104", "1075", "--model", "acme-mini", "--local"] | ["plans#104", "1075"] | { model: "acme-mini", local: true, rework: false }
    LEAVES[:build_node] | :build_node | ["plans#104", "1075", "--rework", "--local"] | ["plans#104", "1075"] | { model: nil, local: true, rework: true }
    LEAVES[:build] | :build | ["104"] | ["104"] | { reach: false, dry: false, local: false, jobs: nil, watch: false, model: nil, json: false }
    LEAVES[:build] | :build | ["plans#104", "--reach", "--dry", "--local", "--jobs", "3", "--watch", "--model", "acme-mini", "--json"] | ["plans#104"] | { reach: true, dry: true, local: true, jobs: 3, watch: true, model: "acme-mini", json: true }
    LEAVES[:drive] | :drive | ["104", "--record", "20261223T100000Z-ab12"] | ["104"] | { record: "20261223T100000Z-ab12", dispatched: false, reach: false, dry: false, jobs: nil, watch: false, model: nil, paused: false, attended: false }
    LEAVES[:drive] | :drive | ["plans#104", "--record", "20261223T100000Z-ab12", "--dispatched", "--reach", "--dry", "--jobs", "3", "--watch", "--model", "acme-mini", "--paused", "--attended"] | ["plans#104"] | { record: "20261223T100000Z-ab12", dispatched: true, reach: true, dry: true, jobs: 3, watch: true, model: "acme-mini", paused: true, attended: true }
    LEAVES[:open] | :open | ["104"] | ["104"] | { reach: false, local: false }
    LEAVES[:open] | :open | ["plans#104", "--reach", "--local"] | ["plans#104"] | { reach: true, local: true }
    LEAVES[:hold] | :hold | ["104"] | ["104"] | {}
    LEAVES[:resume] | :resume | ["ai-flow#253"] | ["ai-flow#253"] | {}
    LEAVES[:rework] | :rework | ["1281"] | ["1281"] | {}
    LEAVES[:rework] | :rework | ["dev#1281"] | ["dev#1281"] | {}
    LEAVES[:apply_workflows] | :apply_workflows | ["1187"] | ["1187"] | { dry: false }
    LEAVES[:apply_workflows] | :apply_workflows | ["https://github.com/d3mlabs/dev/pull/1187", "--dry"] | ["https://github.com/d3mlabs/dev/pull/1187"] | { dry: true }
    LEAVES[:init] | :init | [] | [] | {}
    LEAVES[:watch] | :watch | [] | [nil] | {}
    LEAVES[:watch] | :watch | ["104"] | ["104"] | {}
    LEAVES[:watch] | :watch | ["20261223T100000Z-ab12"] | ["20261223T100000Z-ab12"] | {}
    LEAVES[:stop] | :stop | ["104"] | ["104"] | {}
    LEAVES[:stop] | :stop | ["20261223T100000Z-ab12"] | ["20261223T100000Z-ab12"] | {}
  end

  test "#{klass} rejects #{args.inspect} with the accessor's usage error: #{reason}" do
    Given "a leaf over an accessor that only expects the host refresh"
    accessor = typed_mock(Dev::Plan::Accessor)
    command = klass.new(accessor_factory: ->(_ui) { accessor }, glyph_probe: -> { nil })

    When "calling it with a malformed argv"
    command.call(args: parsed_args(command, args), context: build_context)

    Then
    1 * accessor.refresh_host
    raises Dev::Plan::Accessor::UsageError

    Where
    klass         | args                 | reason
    LEAVES[:new]  | []                   | "a title is required"
    LEAVES[:new]  | [""]                 | "the title must not be empty"
    LEAVES[:new]  | ["A", "B"]           | "one title only"
    LEAVES[:link] | []                   | "a target is required"
    LEAVES[:link] | ["1", "a.md", "b"]   | "at most a number and a file"
    LEAVES[:pull] | []                   | "a ref is required"
    LEAVES[:pull] | ["1", "2"]           | "one ref only"
    LEAVES[:push] | ["a", "b"]           | "at most one target"
    LEAVES[:graph] | ["1", "2"]          | "one ref only"
    LEAVES[:split] | []                   | "a ref is required"
    LEAVES[:split] | ["1", "2"]           | "one ref only"
    LEAVES[:build_node] | ["104"] | "a plan and a node"
    LEAVES[:build_node] | ["1", "2", "3"] | "exactly two refs"
    LEAVES[:build] | []                    | "a ref is required"
    LEAVES[:build] | ["1", "2"]            | "one ref only"
    LEAVES[:build] | ["1", "--jobs", "0"]  | "--jobs takes a positive count"
    LEAVES[:build] | ["1", "--jobs", "two"] | "--jobs takes a count"
    LEAVES[:drive] | ["--record", "20261223T100000Z-ab12"] | "a ref is required"
    LEAVES[:drive] | ["1"] | "--record is required"
    LEAVES[:drive] | ["1", "2", "--record", "20261223T100000Z-ab12"] | "one ref only"
    LEAVES[:drive] | ["1", "--record", "20261223T100000Z-ab12", "--jobs", "0"] | "--jobs takes a positive count"
    LEAVES[:open] | []                     | "a ref is required"
    LEAVES[:open] | ["1", "2"]             | "one ref only"
    LEAVES[:hold] | []                     | "a ref is required"
    LEAVES[:hold] | ["1", "2"]             | "one ref only"
    LEAVES[:resume] | []                   | "a ref is required"
    LEAVES[:resume] | ["1", "2"]           | "one ref only"
    LEAVES[:rework] | []                   | "a node is required"
    LEAVES[:rework] | ["1", "2"]           | "one node only"
    LEAVES[:apply_workflows] | []          | "a PR is required"
    LEAVES[:apply_workflows] | ["1", "2"]  | "one PR only"
    LEAVES[:init] | ["extra"] | "init takes no arguments"
    LEAVES[:watch] | ["1", "2"] | "one ref or id at most"
    LEAVES[:stop] | []          | "a ref or id is required"
    LEAVES[:stop] | ["1", "2"]  | "one ref or id only"
  end

  test "#{klass} refuses the retired #{flag} before the accessor is touched, the message naming #{replacement} (dev#1163, dev#1262)" do
    Given "the leaf, and the vocabulary parsing its argv as the CLI does"
    command = klass.new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })

    When
    error = assert_raises(Dev::Cli::FlagVocabulary::RetiredFlagError) { parsed_args(command, ["104", flag]) }

    Then "unknown, and the replacement named; neither the live vocabulary nor completion offers the old spelling"
    error.is_a?(Dev::Cli::FlagVocabulary::UnknownFlagError)
    error.message == message
    command.flags.map(&:name).include?(replacement)
    !command.flags.map(&:name).include?(flag)

    Where
    klass           | flag        | replacement | message
    LEAVES[:build]  | "--subtree" | "--reach"   | "unknown flag '--subtree' (retired: a bare `build` builds the ref's subtree; --reach follows its blockers into other plans) for 'dev'"
    LEAVES[:build]  | "--yes"     | "--reach"   | "unknown flag '--yes' (retired: nothing is asked; --reach builds into other plans without a question) for 'dev'"
    LEAVES[:graph]  | "--subtree" | "--reach"   | "unknown flag '--subtree' (retired: a bare `graph` shows the ref's subtree; --reach shows its reach across plans) for 'dev'"
    LEAVES[:split]  | "--dry"     | "--apply"   | "unknown flag '--dry' (retired: a bare `split` stages the proposal in the plan's ## Subtasks; --apply applies it) for 'dev'"
  end

  test "open refuses #{flag} as an unknown flag: no flag of open makes it print or dispatch differently than b does — that is build's (dev#1227 tripwire)" do
    Given "the leaf, and the vocabulary parsing its argv as the CLI does"
    command = LEAVES[:open].new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })

    Expect "the vocabulary refuses before the accessor is touched; --reach and --local are build's flags it shares (dev#1238)"
    !command.flags.map(&:name).include?(flag)
    command.flags.map(&:name) == ["--reach", "--local"]
    assert_raises(Dev::Cli::FlagVocabulary::UnknownFlagError) { parsed_args(command, ["104", *argv]) }.is_a?(StandardError)

    Where
    flag      | argv
    "--watch" | ["--watch"]
    "--dry"   | ["--dry"]
    "--json"  | ["--json"]
    "--model" | ["--model", "acme-mini"]
    "--jobs"  | ["--jobs", "3"]
  end

  test "#{klass} spells <ref> for a verb naming an issue and --repo for a creating verb, in its usage error and its --help line alike (dev#1183)" do
    Given "the leaf and the usage printer"
    command = klass.new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })
    out = StringIO.new

    When
    Dev::Cli::UsagePrinter.new.print_node(path: ["plan", verb], command: command, out: out)

    Then "the refusal's usage string and the help's first line read the same grammar"
    klass::USAGE == usage
    out.string.lines.first == "#{help}\n"

    Where
    klass         | verb   | usage | help
    LEAVES[:pull] | "pull" | "usage: dev plan pull <ref> [--merge] [--org]" | "Usage: dev plan pull <ref>"
    LEAVES[:push] | "push" | "usage: dev plan push [<file>|<ref>] [--org] [--force]" | "Usage: dev plan push [<file>|<ref>]"
    LEAVES[:link] | "link" | "usage: dev plan link <ref> [<file>] [--org] | link <file> [--org | --repo <owner/repo>] [--parent <ref>] [--blocked-by <ref>]..." | "Usage: dev plan link <ref> [<file>] | <file>"
    LEAVES[:new]  | "new"  | "usage: dev plan new \"<title>\" [--blank] [--org | --repo <owner/repo>] [--parent <ref>] [--blocked-by <ref>]..." | "Usage: dev plan new <title>"
  end

  test "#{klass} lists --repo: it creates an issue and needs a home for it (dev#1183)" do
    Given "the leaf"
    command = klass.new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })

    Expect "the vocabulary reads the flag's value"
    command.flags.map(&:name).include?("--repo")
    parsed_args(command, ["x", "--repo", "ai-flow"]).value("--repo") == "ai-flow"

    Where
    klass           | _
    LEAVES[:new]    | 0
    LEAVES[:link]   | 0
  end

  test "#{klass} refuses --repo as an unknown flag: the ref names its repo, so a second way to say it is not offered (dev#1183 tripwire)" do
    Given "the leaf"
    command = klass.new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })

    Expect "the vocabulary refuses before the accessor is touched"
    !command.flags.map(&:name).include?("--repo")
    assert_raises(Dev::Cli::FlagVocabulary::UnknownFlagError) { parsed_args(command, ["104", "--repo", "ai-flow"]) }.is_a?(StandardError)

    Where
    klass           | _
    LEAVES[:pull]   | 0
    LEAVES[:push]   | 0
  end

  test "#{klass} #{probed ? "asks the terminal how far a selector glyph advances before drawing, and draws by the answer" : "never asks the terminal about glyphs"}" do
    Given "a leaf over an accepting accessor, and a probe that answers one cell"
    accessor = typed_mock(Dev::Plan::Accessor)
    accessor.stubs(:refresh_host)
    accessor.stubs(verb)
    probe = typed_mock(Dev::Plan::GlyphProbe)
    probe.stubs(:advance).with("⏸️").returns(1)
    asked = 0
    command = klass.new(accessor_factory: ->(_ui) { accessor }, glyph_probe: lambda {
      asked += 1
      probe
    })

    When "the leaf runs"
    command.call(args: parsed_args(command, args), context: build_context)

    Then "the probe was consulted once for a drawing leaf and never otherwise; the measure follows the answer"
    asked == (probed ? 1 : 0)
    Dev::Plan::DisplayWidth.cells("⏸️") == (probed ? 1 : 2)

    Cleanup
    Dev::Plan::DisplayWidth.calibrate(Dev::Plan::DisplayWidth::DEFAULT_SELECTOR_ADVANCE)

    Where
    klass           | verb    | args    | probed
    LEAVES[:graph]  | :graph  | ["106"] | true
    LEAVES[:build]  | :build  | ["106"] | true
    LEAVES[:open]   | :open   | ["106"] | true
    LEAVES[:watch]  | :watch  | []      | true
    LEAVES[:pull]   | :pull   | ["12"]  | false
    LEAVES[:status] | :status | []      | false
  end

  test "a drawing leaf off a terminal — the probe answers nothing — draws by the default measure" do
    Given "graph over a probe factory that finds no terminal"
    accessor = typed_mock(Dev::Plan::Accessor)
    accessor.stubs(:refresh_host)
    accessor.stubs(:graph)
    command = LEAVES[:graph].new(accessor_factory: ->(_ui) { accessor }, glyph_probe: -> { nil })

    When
    command.call(args: parsed_args(command, ["106"]), context: build_context)

    Then
    Dev::Plan::DisplayWidth.cells("⏸️") == Dev::Plan::DisplayWidth::DEFAULT_SELECTOR_ADVANCE
  end

  test "the default probe factory is a host seam: refused under the guard, naming glyph_probe:" do
    Given "the guard armed, as the harness leaves it"
    command = LEAVES[:graph].new(accessor_factory: ->(_ui) { typed_mock(Dev::Plan::Accessor) })

    When
    error = assert_raises(Dev::HostProbeGuard::ProbedError) { command.send(:glyph_probe) }

    Then
    error.message.include?("glyph_probe:")
  end

  test "the default probe factory, lifted, answers nothing when stdin is off the terminal — a job, a pipe" do
    Given "the guard lifted and stdin off the terminal"
    guard = allow_host_probes
    stdin_before = STDIN.dup
    STDIN.reopen(File::NULL)

    When
    probe = Dev::Cli::Builtins::PlanVerbCommand::DEFAULT_GLYPH_PROBE.call

    Then
    probe.nil?

    Cleanup
    STDIN.reopen(stdin_before)
    stdin_before.close
    restore_host_probe_guard(guard)
  end

  test "hook-after-edit refreshes the host, then hands the injected stdin payload to the accessor" do
    Given "a hook leaf over an expecting accessor and a payload stream"
    input = StringIO.new('{"file_path":"x"}')
    accessor = typed_mock(Dev::Plan::Accessor)
    sequence = sequence("hook")
    # call order: the hook's one job is running the host refresh before handing over the payload
    accessor.expects(:refresh_host).once.in_sequence(sequence)
    accessor.expects(:hook_after_edit).with(input).once.in_sequence(sequence)
    command = LEAVES[:hook].new(accessor_factory: ->(_ui) { accessor }, input: input)

    When "the hook fires"
    command.call(args: no_args, context: build_context)

    Then "the expectations hold"
    true
  end

  test "#{klass} rejects stray arguments with the accessor's usage error" do
    Given "a leaf over an accessor that only expects the host refresh"
    accessor = typed_mock(Dev::Plan::Accessor)
    command = klass.new(accessor_factory: ->(_ui) { accessor })

    When "calling it with an argument it takes none of"
    command.call(args: parsed_args(command, ["extra"]), context: build_context)

    Then
    1 * accessor.refresh_host
    raises Dev::Plan::Accessor::UsageError

    Where
    klass           | _
    LEAVES[:status] | 0
    LEAVES[:hook]   | 0
  end

  test "the default factory builds a real accessor anchored at the workspace" do
    Given "a plain git checkout as cwd and tmpdir-scoped config"
    dir = Dir.mktmpdir("plan-leaf-default-")
    FileUtils.mkdir_p(File.join(dir, "repo", ".git"))
    saved = { "XDG_CONFIG_HOME" => ENV["XDG_CONFIG_HOME"], "XDG_DATA_HOME" => ENV["XDG_DATA_HOME"] }
    ENV["XDG_CONFIG_HOME"] = File.join(dir, "config")
    ENV["XDG_DATA_HOME"] = File.join(dir, "data")

    When "calling the production factory from inside the checkout"
    accessor = Dir.chdir(File.join(dir, "repo")) do
      Dev::Cli::Builtins::PlanVerbCommand::DEFAULT_ACCESSOR_FACTORY.call(RecordingUi.new)
    end

    Then "a real accessor comes back"
    accessor.is_a?(Dev::Plan::Accessor)

    Cleanup
    saved.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
    FileUtils.rm_rf(dir)
  end

  private

  def build_context(ui = RecordingUi.new)
    Dev::Cli::ExecutionContext.new(ui: ui)
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/builtins/run_command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/deps/dependency"
require "dev/enrolled_runner_lookup"
require "dev/environment_image"
require "dev/host_environment"
require "dev/cli/host_rule"
require "dev/lifecycle"
require "dev/cli/lifecycle_executor"
require "dev/cli/placement"
require "dev/settings"
require "dev/cli/target_placement"
require "fileutils"
require "pathname"
require "stringio"
require "support/scripted_remote"
require "tmpdir"

# The verb end to end through the LifecycleExecutor, over a real project
# root with a real run script and a real store in a temp data root. Every
# target is placed on the host and the machine is declared linux64, so
# the dispatch is native wherever the suite runs; the remote cases force
# it with `--runner` over a scripted forge (ScriptedRemote), and the
# executability cases place a build in an image.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunCommandTest < Minitest::Test
  include SorbetHelper

  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("run-command-"))
    @project = @root / "project"
    @project.mkpath
    (@project / "run.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/ran.txt"
      echo "$DEV_STAGE" >> "$DEV_STAGE/ran.txt"
      pwd >> "$DEV_STAGE/ran.txt"
      for arg; do echo "[$arg]" >> "$DEV_STAGE/ran.txt"; done
    SH
    @out = StringIO.new
    @ui = typed_mock(Dev::Ui)
    @remote = ScriptedRemote.new(root: @project, ui: @ui)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def client
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d", desc: "Client", platforms: [PLATFORM::Linux64, PLATFORM::Win64], configs: [CONFIG::Development, CONFIG::Release],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "true"),
      launcher: Dev::Lifecycle::LauncherSpec::Script.new(command: "sh ./run.sh"),
    )
  end

  def failing
    Dev::Lifecycle::TargetDeclaration.new(
      name: "opencell", desc: "Sim", builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "true"),
      launcher: Dev::Lifecycle::LauncherSpec::Script.new(command: "exit 7"),
    )
  end

  def gem_declaration
    Dev::Lifecycle::TargetDeclaration.new(name: "rspock", desc: "The gem")
  end

  def targets
    @targets ||= [client, failing, gem_declaration]
  end

  def store
    Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: targets, data_root: (@root / "data").to_s)
  end

  # The stage `dev build` would leave, made directly: `run` never builds.
  def stage_for(name)
    store.stage_dir(Dev::Lifecycle::Target.parse(name, targets)).tap(&:mkpath)
  end

  def dispatcher(placements: host_placements)
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: (@root / "no-marker").to_s), inside_container: false)
    settings = Dev::Settings.new(config_path: (@root / "config.yml").to_s, system_config_path: (@root / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(
      host_rule: host_rule, remotes: @remote.remotes, enrolled: NoneEnrolled.new, settings: settings,
    )
    Dev::Cli::TargetDispatcher.new(placements: placements, resolver: resolver)
  end

  def host_placements
    targets.to_h do |target|
      axis = target.platforms? ? target.platforms : [nil]
      placements = axis.to_h { |platform| [platform, Dev::Cli::Placement::Host.new] }
      [target.name, Dev::Cli::TargetPlacement.new(declaration: target, placements: placements, host_platform: PLATFORM::Linux64)]
    end
  end

  # A Linux image that cross-produces win64: it builds the client's win64
  # build and cannot run it.
  def linux_image
    Dev::EnvironmentImage.from_pin(
      Dev::Deps::Dependency.new(
        name: "cellbound-3d-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
        metadata: {
          "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
          "registry" => "ghcr.io/d3mlabs", "apt" => [], "target_platforms" => ["linux64", "win64"],
        },
      ),
    )
  end

  def image_placements
    placements = host_placements
    placements["cellbound-3d"] = Dev::Cli::TargetPlacement.new(
      declaration: client,
      placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Image.new(image: linux_image), PLATFORM::Win64 => Dev::Cli::Placement::Image.new(image: linux_image) },
      host_platform: PLATFORM::Linux64,
    )
    placements
  end

  def staging
    Dev::Lifecycle::Channel.new(
      name: "staging", accepts: [Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64-dev", targets)],
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam"),
    )
  end

  def command(dispatcher: self.dispatcher, channels: [])
    selector = Dev::Cli::TargetSelector.new(declarations: targets)
    Dev::Cli::Builtins::RunCommand.new(
      selector: selector,
      dispatcher: dispatcher,
      listing: Dev::Cli::TargetListing.new(targets: targets, dispatcher: dispatcher),
      ports: Dev::Lifecycle::Ports.new(project_root: @project),
      store: store,
      channels: channels,
      out: @out,
    )
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: @ui, project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
  end

  def execute(verb, *words)
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, words), context: context)
  end

  test "`dev run <target>` runs the named target from its stage, at the project root, env from the target" do
    Given "the target staged"
    stage = stage_for("cellbound-3d-linux64-dev")

    When
    execute(command, "cellbound-3d-linux64-dev")

    Then
    (stage / "ran.txt").read == "cellbound-3d linux64 dev\n#{stage}\n#{@project.realpath}\n"
    @out.string == "ran cellbound-3d-linux64-dev (sh ./run.sh)\n"
  end

  test "a name spanning both platforms resolves to the one this host executes: the linux64 target on a linux64 host" do
    Given "the client's dev targets staged on both platforms; the host is linux64 and produces no win64"
    stage_for("cellbound-3d-win64-dev")
    stage_for("cellbound-3d-linux64-dev")

    When
    execute(command, "cellbound-3d-dev")

    Then
    @out.string == "ran cellbound-3d-linux64-dev (sh ./run.sh)\n"
  end

  test "#{words.inspect} is refused as ambiguous once the host has narrowed: #{said}" do
    When
    execute(command, *words)

    Then
    error = raises(Dev::Cli::TargetSelector::AmbiguousTargetError)
    error.message.include?(said)
    @out.string == ""

    Where
    words                 | said
    # bare: the runnable targets this host executes — the client's two linux64 ones and the sim
    []                    | "the project declares 3 targets: cellbound-3d-linux64-dev, cellbound-3d-linux64-release, opencell — name one"
    # the client: four runnable, two executable here
    ["cellbound-3d"]      | "'cellbound-3d' admits 2 targets: cellbound-3d-linux64-dev, cellbound-3d-linux64-release — name one"
    # neither win64 target executes here: the narrowing leaves nothing and steps aside, and the rule refuses both
    ["cellbound-3d-win64"] | "'cellbound-3d-win64' admits 2 targets: cellbound-3d-win64-dev, cellbound-3d-win64-release — name one"
  end

  test "bare `dev run` in a project declaring one runnable target runs it: nothing was chosen" do
    Given
    @targets = [failing, gem_declaration]
    stage_for("opencell")

    When
    execute(command)

    Then "the sim ran (and exited as it does)"
    error = raises(Dev::Lifecycle::ScriptLauncher::LaunchFailedError)
    error.exit_status == 7
  end

  test "the words after `--` reach the command whole, in order, and the build is read from the words before it: #{words.inspect}" do
    Given
    stage = stage_for(expected)

    When
    execute(command, *words)

    Then
    (stage / "ran.txt").read.lines.map(&:chomp).drop(3) == args.map { |arg| "[#{arg}]" }
    @out.string == "ran #{expected} (sh ./run.sh)\n"

    Where
    words | expected | args
    ["cellbound-3d-release", "--", "-NullRHI"] | "cellbound-3d-linux64-release" | ["-NullRHI"]
    ["cellbound-3d-linux64-dev", "--", "-NullRHI", "-ExecCmds=Automation RunTests Snappy"] | "cellbound-3d-linux64-dev" | ["-NullRHI", "-ExecCmds=Automation RunTests Snappy"]
    ["cellbound-3d-release", "--", "--target", "not-a-flag-here"] | "cellbound-3d-linux64-release" | ["--target", "not-a-flag-here"]
    ["cellbound-3d-dev", "--"] | "cellbound-3d-linux64-dev" | []
  end

  test "a target with no `run:` is refused by name before anything is placed or read" do
    When
    execute(command, "rspock")

    Then
    error = raises(Dev::Cli::Builtins::RunCommand::NotRunnableError)
    error.message == "target 'rspock' declares no `run:` — nothing executes it; declare `run: <command>` under the target to run one"
    @out.string == ""
  end

  test "`run` does not build: a runnable target with no stage is refused, naming the build to make first" do
    When
    execute(command, "cellbound-3d-dev")

    Then
    error = raises(Dev::Cli::Builtins::RunCommand::NotBuiltError)
    error.message == "`cellbound-3d-linux64-dev` has no stage at #{store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets))}: " \
      "`run` does not build — `dev build cellbound-3d-linux64-dev` first"
    @out.string == ""
  end

  test "the command's exit status is the verb's: a nonzero exit short-circuits the report and bubbles with the status" do
    Given
    stage_for("opencell")

    When
    execute(command, "opencell")

    Then
    error = raises(Dev::Lifecycle::ScriptLauncher::LaunchFailedError)
    error.exit_status == 7
    @out.string == ""
  end

  test "a build placed in an image that cannot execute its platform is refused, naming the placement and the channel that ships it" do
    Given "the client's win64 build placed in the Linux image, staged, with a channel accepting it"
    stage_for("cellbound-3d-win64-dev")

    When
    execute(command(dispatcher: dispatcher(placements: image_placements), channels: [staging]), "cellbound-3d-win64-dev")

    Then
    error = raises(Dev::Cli::Builtins::RunCommand::NoExecutingHostError)
    error.message == "no host here can execute win64: `cellbound-3d-win64-dev` is placed on cellbound-3d-linux, " \
      "which is not a win64 environment; `dev deploy staging` ships it to one that can"
    @out.string == ""
  end

  test "the refusal names no channel when none accepts the build" do
    When
    execute(command(dispatcher: dispatcher(placements: image_placements)), "cellbound-3d-win64-dev")

    Then
    error = raises(Dev::Cli::Builtins::RunCommand::NoExecutingHostError)
    error.message == "no host here can execute win64: `cellbound-3d-win64-dev` is placed on cellbound-3d-linux, which is not a win64 environment"
  end

  test "a host build of another platform is refused as `build` refuses it: the host does not produce it" do
    Given "the client's win64 build on a linux64 host"

    When
    execute(command, "cellbound-3d-win64-dev")

    Then
    raises Dev::Cli::Builtins::RunCommand::NoExecutingHostError
  end

  test "`--runner` sends the verb to the label as `run <target> -- <arg>…` over the snapshot, runs nothing here, and skips the executability question" do
    Given "the win64 build in the Linux image, a runner named"
    @remote.install_workflow

    When
    execute(command(dispatcher: dispatcher(placements: image_placements)), "cellbound-3d-win64-dev", "--runner", "win64-pool", "--", "-NullRHI")

    Then "the host runs the build by its full name with the words behind the terminator; nothing ran or was reported here"
    1 * @ui.print_remote_crossing(destination: "on win64-pool", workspace: ScriptedRemote::WORKSPACE)
    @remote.dispatched_verbs == "run cellbound-3d-win64-dev -- -NullRHI"
    @remote.dispatched_inputs == { "verbs" => "run cellbound-3d-win64-dev -- -NullRHI", "runner" => "win64-pool", "fetch" => "false" }
    @remote.sync.synced == ["win64-pool"]
    @out.string == ""
  end

  test "`--runner` refuses, before anything crosses, a word the workflow's text input cannot carry whole" do
    Given
    @remote.install_workflow

    When
    execute(command, "cellbound-3d-linux64-dev", "--runner", "linux-pool", "--", "-ExecCmds=Automation RunTests")

    Then
    raises Dev::Lifecycle::VerbInvocation::UnspeakableWordError
    @remote.dispatched_verbs.nil?
    @remote.sync.synced == []
  end

  test "the verb's traits: Lifecycle section, the dispatch's flags only, the synopsis with the terminator, the runnable targets listed, completions over the fully-qualified names" do
    Given
    verb = command

    Expect
    verb.category == Dev::Cli::Command::Category::Lifecycle
    verb.flags == Dev::Cli::TargetSelector::FLAGS + Dev::Cli::DispatchResolver::FLAGS
    verb.desc.lines.first.chomp == "Run a target's stage through its `run:`, where the target is placed"
    verb.synopsis == "[<target>] [-- <arg>…]"
    verb.positionals.map(&:usage) == ["[<target>]", "[<arg>…]"]
    verb.listing.heading == "Targets"
    verb.listing.subjects.map(&:name) == ["cellbound-3d-linux64-dev", "cellbound-3d-linux64-release", "cellbound-3d-win64-dev",
                                          "cellbound-3d-win64-release", "opencell"]
    verb.listing.subjects.map(&:placement).uniq == [Dev::Cli::Placement::Host.new]
    verb.listing.subjects.map(&:note) == [nil, nil, "(no win64 host here)", "(no win64 host here)", nil]
    verb.completions([]) == ["cellbound-3d-linux64-dev", "cellbound-3d-linux64-release", "cellbound-3d-win64-dev",
                             "cellbound-3d-win64-release", "opencell"]
  end

  test "the listing's note on an unexecutable build names the channel that ships it; a project with no runnable target lists nothing" do
    Given
    noted = command(dispatcher: dispatcher(placements: image_placements), channels: [staging])
    none = Dev::Cli::Builtins::RunCommand.new(
      selector: Dev::Cli::TargetSelector.new(declarations: [gem_declaration]), dispatcher: dispatcher,
      listing: Dev::Cli::TargetListing.new(targets: [gem_declaration], dispatcher: dispatcher),
      ports: Dev::Lifecycle::Ports.new(project_root: @project), store: store, out: @out,
    )

    Expect
    noted.listing.subjects.map { |subject| [subject.name, subject.placement.name, subject.note] } == [
      ["cellbound-3d-linux64-dev", "cellbound-3d-linux", nil],
      ["cellbound-3d-linux64-release", "cellbound-3d-linux", nil],
      ["cellbound-3d-win64-dev", "cellbound-3d-linux", "(no win64 host here; `dev deploy staging` ships it to one that can)"],
      ["cellbound-3d-win64-release", "cellbound-3d-linux", "(no win64 host here)"],
      ["opencell", "host", nil],
    ]
    none.listing.nil?
    none.completions([]) == []
  end
end

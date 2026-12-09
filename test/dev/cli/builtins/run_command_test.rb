# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/builtins/build_command"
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
require "support/lifecycle_fixtures"
require "support/recording_ui"
require "support/scripted_remote"
require "tmpdir"

# The verb end to end through the LifecycleExecutor, over a real project
# root with a real build script and a real run script — each appending
# one line to a seam log, which is how a test reads their order — and a
# real store in a temp data root. Every target is placed on the host and
# the machine is declared linux64, so the dispatch is native wherever the
# suite runs; the remote cases force it with `--runner` over a scripted
# forge (ScriptedRemote), and the executability cases place a build in
# an image.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunCommandTest < Minitest::Test
  include SorbetHelper
  include LifecycleFixtures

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
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/built.txt"
      echo build >> "#{@root}/seam.log"
    SH
    (@project / "run.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/ran.txt"
      echo "$DEV_STAGE" >> "$DEV_STAGE/ran.txt"
      pwd >> "$DEV_STAGE/ran.txt"
      for arg; do echo "[$arg]" >> "$DEV_STAGE/ran.txt"; done
      echo run >> "#{@root}/seam.log"
    SH
    @out = StringIO.new
    @makes = []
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
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
      launcher: Dev::Lifecycle::LauncherSpec::Script.new(command: "sh ./run.sh"),
    )
  end

  def failing
    Dev::Lifecycle::TargetDeclaration.new(
      name: "opencell", desc: "Sim", builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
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

  # The seam log's lines: `build` and `run`, in the order the scripts ran.
  def seam_log
    (@root / "seam.log").file? ? (@root / "seam.log").readlines(chomp: true) : []
  end

  # A stage as `dev build` leaves it, made directly: what `--no-build`
  # runs over, and what a build empties.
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

  # A Linux image the client's win64 build is placed in: it cross-builds
  # the client and cannot run it.
  def linux_image
    Dev::EnvironmentImage.from_pin(
      Dev::Deps::Dependency.new(
        name: "cellbound-3d-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
        metadata: {
          "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
          "registry" => "ghcr.io/d3mlabs", "apt" => [],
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

  # `build` as the role `run` makes its stage through: here the builder
  # alone — what making installs and builds first is BuildCommand's own
  # test's; the composition is asserted by the makes it records.
  def build_role
    makes = @makes
    build = typed_mock(Dev::Cli::Builtins::BuildCommand)
    build.define_singleton_method(:make) do |target, stage, builder, context:|
      makes << [target, stage, builder, context]
      builder.build(target, stage)
    end
    build
  end

  def command(dispatcher: self.dispatcher, channels: [], build: build_role, peers: empty_peers(targets, @project))
    selector = Dev::Cli::TargetSelector.new(declarations: targets)
    Dev::Cli::Builtins::RunCommand.new(
      selector: selector,
      dispatcher: dispatcher,
      listing: Dev::Cli::TargetListing.new(targets: targets, dispatcher: dispatcher),
      ports: Dev::Lifecycle::Ports.new(project_root: @project),
      store: store,
      build:,
      peers:,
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

  test "`dev run <target>` builds the named target into its stage, then runs it from there, at the project root, env from the target" do
    Given "a stage a previous build left, holding a file of its own"
    stage = stage_for("cellbound-3d-linux64-dev")
    (stage / "stale.txt").write("from a previous build")

    When
    execute(command, "cellbound-3d-linux64-dev")

    Then "the builder ran first over an emptied stage, the launcher over what it left; the verb reports the run alone"
    seam_log == %w[build run]
    !(stage / "stale.txt").exist?
    (stage / "built.txt").read == "cellbound-3d linux64 dev\n"
    (stage / "ran.txt").read == "cellbound-3d linux64 dev\n#{stage}\n#{@project.realpath}\n"
    @out.string == "ran cellbound-3d-linux64-dev (sh ./run.sh)\n"
  end

  test "a target never built before runs: the build makes the stage the launcher reads" do
    Given "no stage for the target"
    stage = store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets))

    When
    execute(command, "cellbound-3d-dev")

    Then
    stage.directory?
    seam_log == %w[build run]
    (stage / "ran.txt").file?
  end

  test "`run` makes the stage through `build`: the target, its stage and its builder, in the run's context (dev#796)" do
    Given
    ctx = context

    When
    Dev::Cli::LifecycleExecutor.new.execute(command, args: parsed_args(command, ["cellbound-3d-linux64-dev"]), context: ctx)

    Then "one make, of what `before` resolved, before the launch"
    target = Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets)
    @makes.length == 1
    made_target, made_stage, made_builder, made_context = @makes.fetch(0)
    made_target == target
    made_stage == store.stage_dir(target)
    made_builder.is_a?(Dev::Lifecycle::ScriptBuilder)
    made_context.equal?(ctx)
    seam_log == %w[build run]
  end

  test "`--no-build` runs the stage as it is: nothing of `build` runs — no make, so no install, no dependency, no builder — and what the stage held stays" do
    Given "a stage left by hand"
    stage = stage_for("cellbound-3d-linux64-dev")
    (stage / "stale.txt").write("kept")

    When
    execute(command, "cellbound-3d-linux64-dev", "--no-build")

    Then
    @makes.empty?
    seam_log == %w[run]
    (stage / "stale.txt").read == "kept"
    (stage / "ran.txt").file?
    @out.string == "ran cellbound-3d-linux64-dev (sh ./run.sh)\n"
  end

  # The role `run` places peers through: here one that appends to the
  # seam log and answers one placed peer — what RuntimePeers resolves
  # from the lock is its own test's.
  def peers_role(placed)
    seam = @root / "seam.log"
    peers = typed_mock(Dev::Lifecycle::RuntimePeers)
    peers.define_singleton_method(:place) do |target|
      seam.open("a") { |log| log.puts "peers #{target}" }
      placed
    end
    peers
  end

  def placed_sml
    export = Dev::Lifecycle::Manifest::Release::Export.new(
      address: Dev::Deps::PackageAddress.new(integration: :ficsit, name: "SML"), version: "3.11.1", targets: ["SML-server-linux64"],
    )
    peer = Dev::Lifecycle::Peer.new(
      export:, target: Dev::Deps::DependencyTarget.parse("SML-server-linux64", dependency: "SML"),
      path: Pathname("FactoryGame/Mods/SML"), integrity: "SHA256=bb",
    )
    Dev::Lifecycle::PeerPlacement::PlacedPeer.new(peer:, dir: @root / "depot" / "FactoryGame" / "Mods" / "SML", refreshed: true)
  end

  test "the target's peers are placed between the make and the launch, #{flag.inspect} or not, and each is noted (dev#851)" do
    Given "a stage for the flag's sake, and a context recording its notes"
    stage_for("cellbound-3d-linux64-dev")
    ui = RecordingUi.new
    ctx = Dev::Cli::ExecutionContext.new(ui:, project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
    verb = command(peers: peers_role([placed_sml]))

    When
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, ["cellbound-3d-linux64-dev", *flag]), context: ctx)

    Then "the peers went in after whatever built and before the launch; the note names the peer and where it went"
    seam_log == [*("build" unless flag), "peers cellbound-3d-linux64-dev", "run"]
    ui.events.map(&:text) == ["{{v}} peer SML-server-linux64 3.11.1 → #{@root / "depot" / "FactoryGame" / "Mods" / "SML"}"]

    Where
    flag
    nil
    "--no-build"
  end

  test "`--no-build` over a target with no stage is refused naming the flag and the build to make; nothing runs" do
    When
    execute(command, "cellbound-3d-dev", "--no-build")

    Then
    error = raises(Dev::Cli::Builtins::RunCommand::NotBuiltError)
    error.message == "`cellbound-3d-linux64-dev` has no stage at #{store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets))}: " \
      "`--no-build` given and nothing built it — `dev run cellbound-3d-linux64-dev` without the flag builds first, or `dev build cellbound-3d-linux64-dev`"
    seam_log == []
    @out.string == ""
  end

  test "a builder that fails ends the run before the launcher, with the builder's error" do
    Given
    (@project / "build.sh").write("exit 3\n")

    When
    execute(command, "cellbound-3d-linux64-dev")

    Then
    raises(Dev::Lifecycle::ScriptBuilder::BuildScriptFailedError)
    seam_log == []
    @out.string == ""
  end

  test "a name spanning both platforms resolves to the one this host executes: the linux64 target on a linux64 host, which produces no win64" do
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

    When
    execute(command)

    Then "the sim was built and ran (and exited as it does)"
    error = raises(Dev::Lifecycle::ScriptLauncher::LaunchFailedError)
    error.exit_status == 7
    seam_log == %w[build]
  end

  test "the words after `--` reach the command whole, in order, and the build is read from the words before it: #{words.inspect}" do
    When
    execute(command, *words)

    Then
    stage = store.stage_dir(Dev::Lifecycle::Target.parse(expected, targets))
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

  test "the command's exit status is the verb's: a nonzero exit short-circuits the report and bubbles with the status" do
    When
    execute(command, "opencell")

    Then
    error = raises(Dev::Lifecycle::ScriptLauncher::LaunchFailedError)
    error.exit_status == 7
    @out.string == ""
  end

  test "a build placed in an image that cannot execute its platform is refused, naming the placement and the channel that ships it" do
    When "the client's win64 build, placed in the Linux image, with a channel accepting it"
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

  test "`--runner` sends the verb to the label as `run <target>#{suffix} -- <arg>…` over the snapshot, builds and runs nothing here, and skips the executability question" do
    Given "the win64 build in the Linux image, a runner named"
    @remote.install_workflow

    When
    execute(command(dispatcher: dispatcher(placements: image_placements)), "cellbound-3d-win64-dev", *extra, "--runner", "win64-pool", "--", "-NullRHI")

    Then "the host runs the build by its full name, the seam's flag kept, the words behind the terminator; nothing ran or was reported here"
    1 * @ui.print_remote_crossing(destination: "on win64-pool", workspace: ScriptedRemote::WORKSPACE)
    @remote.dispatched_verbs == "run cellbound-3d-win64-dev#{suffix} -- -NullRHI"
    @remote.dispatched_inputs == { "verbs" => "run cellbound-3d-win64-dev#{suffix} -- -NullRHI", "runner" => "win64-pool", "fetch" => "false" }
    @remote.sync.synced == ["win64-pool"]
    seam_log == []
    @out.string == ""

    Where
    extra          | suffix
    []             | ""
    ["--no-build"] | " --no-build"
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

  test "the verb's traits: Lifecycle section, --no-build and the dispatch's flags, the synopsis with the terminator, the runnable targets listed, completions over the fully-qualified names" do
    Given
    verb = command

    Expect
    verb.category == Dev::Cli::Command::Category::Lifecycle
    verb.flags.map(&:name) == ["--no-build", "--runner", "--container"]
    verb.desc.lines.first.chomp == "Run a target's stage through its `run:`, where the target is placed"
    verb.desc.lines.fetch(1).start_with?("Builds first")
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
      ports: Dev::Lifecycle::Ports.new(project_root: @project), store: store, build: build_role,
      peers: empty_peers([gem_declaration], @project), out: @out,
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

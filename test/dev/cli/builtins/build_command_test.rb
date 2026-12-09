# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/builtins/build_command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/cli/lock_installer"
require "dev/cli/target_demand"
require "dev/deps/demand"
require "dev/deps/selection"
require "dev/enrolled_runner_lookup"
require "dev/host_environment"
require "dev/cli/host_rule"
require "dev/lifecycle"
require "dev/cli/lifecycle_executor"
require "dev/cli/placement"
require "dev/settings"
require "dev/cli/target_placement"
require "fileutils"
require "open3"
require "pathname"
require "stringio"
require "support/scripted_remote"
require "tmpdir"

# The verb end to end through the LifecycleExecutor, over a real project
# root with a real build script and a real store in a temp data root.
# Every target is placed on the host and the machine is declared linux64,
# so the dispatch is native wherever the suite runs; the remote cases
# force it with `--runner` over a scripted forge (ScriptedRemote). The
# lock's install is the one collaborator faked: it records each ask.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::BuildCommandTest < Minitest::Test
  include SorbetHelper

  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config
  SELECTION = Dev::Deps::Selection
  DEMAND = Dev::Deps::Demand
  BUILD_SCRIPT = Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh")

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("build-command-"))
    @project = @root / "project"
    @project.mkpath
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/built.txt"
      echo "$DEV_STAGE" >> "$DEV_STAGE/built.txt"
    SH
    @out = StringIO.new
    @ui = typed_mock(Dev::Ui)
    @remote = ScriptedRemote.new(root: @project, ui: @ui)
    @installs = []
    installs = @installs
    @lock_installer = typed_mock(Dev::Cli::LockInstaller)
    @lock_installer.define_singleton_method(:install) { |project:, selection:, ui:| installs << [project, selection, ui] }
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # Turn the project into a checkout tracking what it holds now.
  def commit_project
    git = ["git", "-C", @project.to_s, "-c", "user.name=t", "-c", "user.email=t@t"]
    Open3.capture2e(*git, "init", "-q")
    Open3.capture2e(*git, "add", ".")
    Open3.capture2e(*git, "commit", "-q", "-m", "one")
  end

  def client
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d", desc: "Client", platforms: [PLATFORM::Linux64], configs: [CONFIG::Development, CONFIG::Release],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
    )
  end

  def refusing
    Dev::Lifecycle::TargetDeclaration.new(name: "opencell", desc: "Sim", builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "exit 2"))
  end

  def gem_declaration
    Dev::Lifecycle::TargetDeclaration.new(name: "rspock", desc: "The gem")
  end

  def targets
    @targets ||= [client, refusing, gem_declaration]
  end

  def store
    Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: targets, data_root: (@root / "data").to_s)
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

  def demand(placements: host_placements)
    Dev::Cli::TargetDemand.new(
      declarations: targets,
      closure: Dev::Lifecycle::Closure.new(declarations: targets, lock_groups: { project: [], build: [], test: [], runtime: [] }),
      placements:,
    )
  end

  def command(dispatcher: self.dispatcher, demand: self.demand)
    selector = Dev::Cli::TargetSelector.new(declarations: targets)
    Dev::Cli::Builtins::BuildCommand.new(
      selector: selector,
      dispatcher: dispatcher,
      listing: Dev::Cli::TargetListing.new(targets: targets, dispatcher: dispatcher),
      ports: Dev::Lifecycle::Ports.new(project_root: @project),
      store: store,
      demand:,
      lock_installer: @lock_installer,
      out: @out,
    )
  end

  def stage_of(name)
    store.stage_dir(Dev::Lifecycle::Target.parse(name, targets))
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: @ui, project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
  end

  def execute(verb, *words)
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, words), context: context)
  end

  test "`dev build <target>` builds the named target into the store's stage, env from the target" do
    Given
    verb = command

    When
    execute(verb, "cellbound-3d-linux64-dev")

    Then "the script ran with the target's axes and wrote into DEV_STAGE; the verb reports the stage"
    stage = store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets))
    (stage / "built.txt").read == "cellbound-3d linux64 dev\n#{stage}\n"
    @out.string == "built cellbound-3d-linux64-dev → #{stage}\n"
  end

  test "#{words.inspect} builds #{expected}: a partial name is enough when it leaves one target" do
    When
    execute(command, *words)

    Then
    @out.string.start_with?("built #{expected} → ")
    (store.stage_dir(Dev::Lifecycle::Target.parse(expected, targets)) / "built.txt").file?

    Where
    words                              | expected
    ["cellbound-3d-linux64-release"]   | "cellbound-3d-linux64-release"
    ["cellbound-3d-release"]           | "cellbound-3d-linux64-release"
    ["cellbound-3d-dev"]               | "cellbound-3d-linux64-dev"
  end

  test "#{words.inspect} is refused as ambiguous: dev never picks between two targets, and there is no default" do
    When
    execute(command, *words)

    Then
    error = raises(Dev::Cli::TargetSelector::AmbiguousTargetError)
    error.message.include?(said)
    @out.string == ""

    Where
    words                      | said
    []                         | "the project declares 4 targets: cellbound-3d-linux64-dev, cellbound-3d-linux64-release, opencell, rspock — name one"
    ["cellbound-3d"]           | "'cellbound-3d' admits 2 targets: cellbound-3d-linux64-dev, cellbound-3d-linux64-release — name one"
    ["cellbound-3d-linux64"]   | "'cellbound-3d-linux64' admits 2 targets"
  end

  test "bare `dev build` in a project declaring one target builds it: nothing was chosen" do
    Given
    @targets = [gem_declaration]
    commit_project

    When
    execute(command)

    Then
    @out.string == "built rspock → #{store.stage_dir(Dev::Lifecycle::Target.parse("rspock", targets))}\n"
  end

  test "a build: script that still reads $DEV_INSTALL builds through the one-release alias, and the verb says so after the report (dev#678)" do
    Given "a script file, named by the builder: line, written for the old key"
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET" > "$DEV_INSTALL/built.txt"
    SH

    When
    execute(command, "cellbound-3d-linux64-dev")

    Then
    stage = store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets))
    (stage / "built.txt").read == "cellbound-3d\n"
    @out.string == <<~OUT
      built cellbound-3d-linux64-dev → #{stage}
      deprecated: the builder: script reads $DEV_INSTALL, one release's alias of $DEV_STAGE — read $DEV_STAGE; the next dev release drops $DEV_INSTALL
    OUT
  end

  test "a target with no build: has the checkout as its stage: the tracked files fill the stage, untracked ones never do (dev#674)" do
    Given "a checkout tracking the build script, with an untracked file beside it"
    commit_project
    (@project / "untracked.txt").write("never ships")

    When
    execute(command, "rspock")

    Then
    stage = store.stage_dir(Dev::Lifecycle::Target.parse("rspock", targets))
    @out.string == "built rspock → #{stage}\n"
    stage.children.map { |child| child.basename.to_s } == ["build.sh"]
  end

  test "a target with no build: outside a git checkout is refused: there are no tracked files to stage" do
    When
    execute(command, "rspock")

    Then
    raises Dev::Lifecycle::CheckoutBuilder::NotACheckoutError
    @out.string == ""
  end

  test "a builder that fails short-circuits the report: the error bubbles" do
    When
    execute(command, "opencell")

    Then
    raises Dev::Lifecycle::ScriptBuilder::BuildScriptFailedError
    @out.string == ""
  end

  test "a build this machine cannot produce where it is placed is refused before the builder runs" do
    Given "the client's linux64 build on the host of a Mac"
    placements = host_placements
    placements["cellbound-3d"] = Dev::Cli::TargetPlacement.new(
      declaration: client, placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos,
    )

    When
    execute(command(dispatcher: dispatcher(placements: placements)), "cellbound-3d-dev")

    Then
    raises Dev::Cli::TargetPlacement::HostDoesNotProduceError
    !store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-dev", targets)).exist?
  end

  test "`--runner` sends the verb to the label as `build <target>` over the snapshot, builds nothing here, and prints the crossing" do
    Given
    @remote.install_workflow

    When
    execute(command, "cellbound-3d-release", "--runner", "linux-pool")

    Then "the host runs the build by its full name, the runner flag left behind; nothing was built or reported here"
    1 * @ui.print_remote_crossing(destination: "on linux-pool", workspace: ScriptedRemote::WORKSPACE)
    @remote.dispatched_verbs == "build cellbound-3d-linux64-release"
    @remote.dispatched_inputs == { "verbs" => "build cellbound-3d-linux64-release", "runner" => "linux-pool", "fetch" => "false" }
    @remote.sync.synced == ["linux-pool"]
    !store.stage_dir(Dev::Lifecycle::Target.parse("cellbound-3d-linux64-release", targets)).exist?
    @out.string == ""
    @remote.out.string.start_with?("dispatched `dev build cellbound-3d-linux64-release` on linux-pool: ")
  end

  test "`--runner` skips the question of whether this machine could produce the build: the runner does" do
    Given "the client's linux64 build on the host of a Mac"
    @remote.install_workflow
    placements = host_placements
    placements["cellbound-3d"] = Dev::Cli::TargetPlacement.new(
      declaration: client, placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos,
    )

    When
    execute(command(dispatcher: dispatcher(placements: placements)), "cellbound-3d-dev", "--runner", "linux-pool")

    Then
    _ * @ui.print_remote_crossing
    @remote.dispatched_verbs == "build cellbound-3d-linux64-dev"
  end

  test "a remote dispatch from a project without the workflow is refused before anything crosses, with the copy named" do
    When
    execute(command, "cellbound-3d-dev", "--runner", "linux-pool")

    Then
    raises Dev::Lifecycle::LifecycleWorkflow::WorkflowMissingError
    @remote.dispatched_verbs.nil?
    @remote.sync.synced == []
  end

  test "the verb's traits: Lifecycle section, the dispatch's flags only, the targets listed with their environment, completions over the fully-qualified names" do
    Given
    verb = command

    Expect
    verb.category == Dev::Cli::Command::Category::Lifecycle
    verb.flags == Dev::Cli::TargetSelector::FLAGS + Dev::Cli::DispatchResolver::FLAGS
    verb.flags.map(&:name) == ["--runner", "--container"]
    verb.desc == "Build a target's stage"
    verb.positionals.map(&:usage) == ["[<target>]"]
    verb.positionals.fetch(0).desc == "the target, as `<name>[-<platform>[-<config>]]`; a partial name, or none, when it leaves one target"
    verb.listing.heading == "Targets"
    verb.listing.subjects.map(&:name) == ["cellbound-3d-linux64-dev", "cellbound-3d-linux64-release", "opencell", "rspock"]
    verb.listing.subjects.map(&:desc) == ["Client", "Client", "Sim", "The gem"]
    verb.listing.subjects.map(&:placement).uniq == [Dev::Cli::Placement::Host.new]
    verb.listing.subjects.map(&:note).uniq == [nil]
    verb.completions([]) == ["cellbound-3d-linux64-dev", "cellbound-3d-linux64-release", "opencell", "rspock"]
  end

  test "the listing notes a host build this machine cannot produce, and leaves an unbound target without a column" do
    Given "the client on a Mac; the other targets unbound (the lock was unreadable)"
    placements = {
      "cellbound-3d" => Dev::Cli::TargetPlacement.new(
        declaration: client, placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos,
      ),
    }
    verb = command(dispatcher: dispatcher(placements: placements))

    Expect
    verb.listing.subjects.map { |subject| [subject.name, subject.placement, subject.note] } == [
      ["cellbound-3d-linux64-dev", Dev::Cli::Placement::Host.new, "(linux64 only)"],
      ["cellbound-3d-linux64-release", Dev::Cli::Placement::Host.new, "(linux64 only)"],
      ["opencell", nil, nil],
      ["rspock", nil, nil],
    ]
  end

  test "`dev build <target>` installs what the target demands of the lock before its builder runs, as `--target <target>` would (dev#796)" do
    Given "an install that notes whether the stage exists yet"
    stage = stage_of("cellbound-3d-linux64-dev")
    built_at_install = []
    @lock_installer.define_singleton_method(:install) { |selection:, **| built_at_install << [selection, (stage / "built.txt").exist?] }

    When
    execute(command, "cellbound-3d-linux64-dev")

    Then "one install, of the target's closure — a builder's default deps — restated by the target's name, before the build"
    built_at_install == [
      [SELECTION.new(targets: ["cellbound-3d-linux64-dev"], demand: DEMAND.new(groups: { build: [PLATFORM::Linux64], project: [PLATFORM::Linux64] })), false],
    ]
    (stage / "built.txt").file?
  end

  test "the install carries the project and the run's Ui" do
    When
    execute(command, "cellbound-3d-linux64-dev")

    Then
    @installs.length == 1
    project, _selection, ui = @installs.fetch(0)
    project.root == @project
    project.name == "cellbound-3d"
    ui.equal?(@ui)
  end

  test "a declaration without edges and without deps installs nothing in particular: the ask is empty, and builds as before" do
    Given
    commit_project

    When
    execute(command, "rspock")

    Then "the gem's closure is its exports' root group only when it is asked for; its own deps are none"
    @installs.map { |_, selection, _| selection } == [SELECTION.new(targets: ["rspock"], demand: DEMAND::NONE)]
    @out.string == "built rspock → #{stage_of("rspock")}\n"
  end

  test "`dev build <target>` builds what the target depends_on first, in order, transitively — each as `build <dependency>`, reported (dev#796)" do
    Given "tests → app → lib, tests naming app first; every target building here"
    @targets = [
      Dev::Lifecycle::TargetDeclaration.new(name: "lib", desc: "Lib", builder: BUILD_SCRIPT, exports: [:runtime]),
      Dev::Lifecycle::TargetDeclaration.new(name: "app", desc: "App", builder: BUILD_SCRIPT, depends_on: ["lib"]),
      Dev::Lifecycle::TargetDeclaration.new(name: "tests", desc: "Tests", builder: BUILD_SCRIPT, depends_on: ["app", "lib"], deps: [:test]),
    ]

    When
    execute(command, "tests")

    Then "lib, then app (its own edge first), then lib again under tests' second edge, then tests — the builder is the make-like rule"
    @out.string == <<~OUT
      built lib → #{stage_of("lib")}
      built app → #{stage_of("app")}
      built lib → #{stage_of("lib")}
      built tests → #{stage_of("tests")}
    OUT
    (stage_of("lib") / "built.txt").file?
    (stage_of("app") / "built.txt").file?
    (stage_of("tests") / "built.txt").file?
    # each build installed its own closure where it ran, before its builder
    @installs.map { |_, selection, _| selection } == [
      SELECTION.new(targets: ["tests"], demand: DEMAND.new(groups: { test: [], build: [], project: [], runtime: [] })),
      SELECTION.new(targets: ["app"], demand: DEMAND.new(groups: { build: [], project: [], runtime: [] })),
      SELECTION.new(targets: ["lib"], demand: DEMAND.new(groups: { build: [], project: [] })),
      SELECTION.new(targets: ["lib"], demand: DEMAND.new(groups: { build: [], project: [] })),
    ]
  end

  test "a dependency placed elsewhere builds there, as `build <dependency>` by its full name; the dependent still builds here (dev#796)" do
    Given "app depends on lib; lib's placement dispatches elsewhere, app's is native"
    @targets = [
      Dev::Lifecycle::TargetDeclaration.new(name: "lib", desc: "Lib", builder: BUILD_SCRIPT),
      Dev::Lifecycle::TargetDeclaration.new(name: "app", desc: "App", builder: BUILD_SCRIPT, depends_on: ["lib"]),
    ]
    crossed = []
    transport = typed_mock(Dev::Cli::Transport::ActionsRunner)
    transport.stubs(:assert_ready!)
    transport.stubs(:destination).returns("on linux-pool")
    transport.stubs(:with_workspace).yields(Dev::Lifecycle::Workspace::Mounted.new(@project))
    transport.define_singleton_method(:run) { |invocation, workspace:| crossed << invocation.words }
    elsewhere = Dev::Cli::Dispatch::Remote.new(transport:, root: @project, ui: @ui)
    dispatcher = typed_mock(Dev::Cli::TargetDispatcher)
    dispatcher.stubs(:dispatch_for).with { |target, **| target.name == "lib" }.returns(elsewhere)
    dispatcher.stubs(:dispatch_for).with { |target, **| target.name == "app" }.returns(Dev::Cli::Dispatch::Native.new)

    When
    execute(command(dispatcher:), "app")

    Then "lib crossed as the verb it is and left no stage here; app installed and built here"
    _ * @ui.print_remote_crossing
    crossed == [["build", "lib"]]
    !stage_of("lib").exist?
    (stage_of("app") / "built.txt").file?
    @installs.map { |_, selection, _| selection.targets } == [["app"]]
    @out.string == "built app → #{stage_of("app")}\n"
  end

  test "a dependency whose builder fails ends the build before the dependent's install or builder" do
    Given
    @targets = [
      Dev::Lifecycle::TargetDeclaration.new(name: "broken", desc: "Broken", builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "exit 2")),
      Dev::Lifecycle::TargetDeclaration.new(name: "app", desc: "App", builder: BUILD_SCRIPT, depends_on: ["broken"]),
    ]

    When
    execute(command, "app")

    Then
    raises Dev::Lifecycle::ScriptBuilder::BuildScriptFailedError
    !stage_of("app").join("built.txt").exist?
    @installs.map { |_, selection, _| selection.targets } == [["app"], ["broken"]]
    @out.string == ""
  end

  test "a target named while the graph is unbound (the lock was unreadable) is refused before anything installs or builds" do
    Given
    unbound = Dev::Cli::TargetDemand.new(declarations: targets, closure: nil, placements: {})

    When
    execute(command(demand: unbound), "cellbound-3d-linux64-dev")

    Then
    raises Dev::Cli::TargetDemand::UnresolvedGraphError
    @installs.empty?
    !stage_of("cellbound-3d-linux64-dev").join("built.txt").exist?
  end
end

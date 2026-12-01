# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/build_dispatcher"
require "dev/cli/build_listing"
require "dev/cli/build_selector"
require "dev/cli/builtins/build_command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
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
# force it with `--runner` over a scripted forge (ScriptedRemote).
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::BuildCommandTest < Minitest::Test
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
    @extra_targets = []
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

  # Make the project a checkout of the mod base's repository at a version:
  # what a path-bound build reads its install path from.
  def checkout_of_mod_base(version: "1.2.3")
    Open3.capture2e("git", "-C", @project.to_s, "init", "-q")
    Open3.capture2e("git", "-C", @project.to_s, "remote", "add", "origin", "https://github.com/JPDuchesne/satisfactory-mod-base.git")
    (@project / "VERSION").write("#{version}\n") if version
  end

  # The mod base: one platform, built where its release installs.
  def mod_base
    Dev::Lifecycle::Target.new(
      name: "satisfactory-mod-base", desc: "The mod base", platforms: [PLATFORM::Linux64],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"), path_bound: true,
    )
  end

  def mod_base_install
    @root / "data/gh/JPDuchesne/satisfactory-mod-base/v1.2.3"
  end

  def client
    Dev::Lifecycle::Target.new(
      name: "cellbound-3d", desc: "Client", platforms: [PLATFORM::Linux64], configs: [CONFIG::Development, CONFIG::Release],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
    )
  end

  def refusing
    Dev::Lifecycle::Target.new(name: "opencell", desc: "Sim", builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "exit 2"))
  end

  def gem_target
    Dev::Lifecycle::Target.new(name: "rspock", desc: "The gem")
  end

  def targets
    [client, refusing, gem_target, *@extra_targets]
  end

  def store
    Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: targets, data_root: (@root / "data").to_s)
  end

  def installs
    Dev::Lifecycle::ReleaseInstalls.new(project_root: @project, store: Dev::Deps::LocalStore.new(data_root: (@root / "data").to_s))
  end

  def dispatcher(placements: host_placements)
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: (@root / "no-marker").to_s), inside_container: false)
    settings = Dev::Settings.new(config_path: (@root / "config.yml").to_s, system_config_path: (@root / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(
      host_rule: host_rule, remotes: @remote.remotes, enrolled: NoneEnrolled.new, settings: settings,
    )
    Dev::Cli::BuildDispatcher.new(placements: placements, resolver: resolver)
  end

  def host_placements
    targets.to_h do |target|
      axis = target.platforms? ? target.platforms : [nil]
      placements = axis.to_h { |platform| [platform, Dev::Cli::Placement::Host.new] }
      [target.name, Dev::Cli::TargetPlacement.new(target: target, placements: placements, host_platform: PLATFORM::Linux64)]
    end
  end

  def command(dispatcher: self.dispatcher)
    selector = Dev::Cli::BuildSelector.new(targets: targets)
    Dev::Cli::Builtins::BuildCommand.new(
      selector: selector,
      dispatcher: dispatcher,
      listing: Dev::Cli::BuildListing.new(targets: targets, dispatcher: dispatcher),
      ports: Dev::Lifecycle::Ports.new(project_root: @project),
      store: store,
      installs: installs,
      out: @out,
    )
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: @ui, project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
  end

  def execute(verb, *words)
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, words), context: context)
  end

  test "bare `dev build` builds the first declared target's default build into the store's stage, env from the build" do
    Given
    verb = command

    When
    execute(verb)

    Then "the script ran with the build's axes and wrote into DEV_STAGE; the verb reports the stage"
    stage = store.stage_dir(Dev::Lifecycle::Build.parse("cellbound-3d-linux64-dev", targets))
    (stage / "built.txt").read == "cellbound-3d linux64 dev\n#{stage}\n"
    @out.string == "built cellbound-3d-linux64-dev → #{stage}\n"
  end

  test "#{words.inspect} builds #{expected}" do
    When
    execute(command, *words)

    Then
    @out.string.start_with?("built #{expected} → ")
    (store.stage_dir(Dev::Lifecycle::Build.parse(expected, targets)) / "built.txt").file?

    Where
    words                                 | expected
    ["cellbound-3d-release"]              | "cellbound-3d-linux64-release"
    ["--target", "cellbound-3d", "--config", "release"] | "cellbound-3d-linux64-release"
    ["cellbound-3d", "--platform", "linux64"]           | "cellbound-3d-linux64-dev"
  end

  test "a build: script that still reads $DEV_INSTALL builds through the one-release alias, and the verb says so after the report (dev#678)" do
    Given "a script file, named by the builder: line, written for the old key"
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET" > "$DEV_INSTALL/built.txt"
    SH

    When
    execute(command)

    Then
    stage = store.stage_dir(Dev::Lifecycle::Build.parse("cellbound-3d-linux64-dev", targets))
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
    stage = store.stage_dir(Dev::Lifecycle::Build.parse("rspock", targets))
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

  test "a path-bound target is built where its release installs: the script sees the install path as DEV_STAGE, the files land in the store's stage (dev#756)" do
    Given "the mod base's checkout at 1.2.3"
    checkout_of_mod_base
    @extra_targets = [mod_base]

    When
    execute(command, "satisfactory-mod-base")

    Then "the install path links to the stage, the script recorded the install path, and the verb reports both"
    stage = store.stage_dir(Dev::Lifecycle::Build.parse("satisfactory-mod-base-linux64", targets))
    mod_base_install.symlink? && mod_base_install.readlink == stage
    (stage / "built.txt").read == "satisfactory-mod-base linux64 \n#{mod_base_install}\n"
    @out.string == "built satisfactory-mod-base-linux64 → #{stage}, bound at #{mod_base_install}\n"
  end

  test "a path-bound build of a version installed on this host is refused before the builder runs" do
    Given "v1.2.3 installed here, as a consumer's `dev up` leaves it"
    checkout_of_mod_base
    @extra_targets = [mod_base]
    mod_base_install.mkpath
    (mod_base_install / ".dev-gh-release").write("v1.2.3")

    When
    execute(command, "satisfactory-mod-base")

    Then
    raises Dev::Lifecycle::ReleaseInstall::InstalledHereError
    !store.stage_dir(Dev::Lifecycle::Build.parse("satisfactory-mod-base-linux64", targets)).exist?
    @out.string == ""
  end

  test "a path-bound build in a checkout with no VERSION is refused: the release it is bound to has no version" do
    Given
    checkout_of_mod_base(version: nil)
    @extra_targets = [mod_base]

    When
    execute(command, "satisfactory-mod-base")

    Then
    error = raises Dev::Lifecycle::ReleaseInstalls::NoVersionError
    error.message == "a path-bound build is made where v<VERSION> installs, and #{@project} has no VERSION file"
    !mod_base_install.exist?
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
      target: client, placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos,
    )

    When
    execute(command(dispatcher: dispatcher(placements: placements)), "cellbound-3d")

    Then
    raises Dev::Cli::TargetPlacement::HostDoesNotProduceError
    !store.stage_dir(Dev::Lifecycle::Build.parse("cellbound-3d-linux64-dev", targets)).exist?
  end

  test "`--runner` sends the verb to the label as `build <build>` over the snapshot, builds nothing here, and prints the crossing" do
    Given
    @remote.install_workflow

    When
    execute(command, "cellbound-3d-release", "--runner", "linux-pool")

    Then "the host runs the build by its full name, the runner flag left behind; nothing was built or reported here"
    1 * @ui.print_remote_crossing(destination: "on linux-pool", workspace: ScriptedRemote::WORKSPACE)
    @remote.dispatched_verbs == "build cellbound-3d-linux64-release"
    @remote.dispatched_inputs == { "verbs" => "build cellbound-3d-linux64-release", "runner" => "linux-pool", "fetch" => "false" }
    @remote.sync.synced == ["linux-pool"]
    !store.stage_dir(Dev::Lifecycle::Build.parse("cellbound-3d-linux64-release", targets)).exist?
    @out.string == ""
    @remote.out.string.start_with?("dispatched `dev build cellbound-3d-linux64-release` on linux-pool: ")
  end

  test "`--runner` skips the question of whether this machine could produce the build: the runner does" do
    Given "the client's linux64 build on the host of a Mac"
    @remote.install_workflow
    placements = host_placements
    placements["cellbound-3d"] = Dev::Cli::TargetPlacement.new(
      target: client, placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos,
    )

    When
    execute(command(dispatcher: dispatcher(placements: placements)), "cellbound-3d", "--runner", "linux-pool")

    Then
    _ * @ui.print_remote_crossing
    @remote.dispatched_verbs == "build cellbound-3d-linux64-dev"
  end

  test "a remote dispatch from a project without the workflow is refused before anything crosses, with the copy named" do
    When
    execute(command, "cellbound-3d", "--runner", "linux-pool")

    Then
    raises Dev::Lifecycle::LifecycleWorkflow::WorkflowMissingError
    @remote.dispatched_verbs.nil?
    @remote.sync.synced == []
  end

  test "the verb's traits: Lifecycle section, the selector's and the dispatch's flags, the builds listed with their environment, completions over the patterns" do
    Given
    verb = command

    Expect
    verb.category == Dev::Cli::Command::Category::Lifecycle
    verb.flags == Dev::Cli::BuildSelector::FLAGS + Dev::Cli::DispatchResolver::FLAGS
    verb.flags.map(&:name) == ["--target", "--platform", "--config", "--runner", "--container"]
    verb.desc == "Build a target's stage"
    verb.positionals.map(&:usage) == ["[<build>]"]
    verb.positionals.fetch(0).desc.end_with?("(default: cellbound-3d-linux64-dev)")
    verb.listing.heading == "Builds"
    verb.listing.subjects.map(&:name) == ["cellbound-3d-linux64-dev", "cellbound-3d-linux64-release", "opencell", "rspock"]
    verb.listing.subjects.map(&:desc) == ["Client", "Client", "Sim", "The gem"]
    verb.listing.subjects.map(&:placement).uniq == [Dev::Cli::Placement::Host.new]
    verb.listing.subjects.map(&:note).uniq == [nil]
    verb.completions([]) == ["cellbound-3d", "cellbound-3d-dev", "cellbound-3d-release", "cellbound-3d-linux64",
                             "cellbound-3d-linux64-dev", "cellbound-3d-linux64-release", "opencell", "rspock"]
  end

  test "the listing notes a host build this machine cannot produce, and leaves an unbound target without a column" do
    Given "the client on a Mac; the other targets unbound (the lock was unreadable)"
    placements = {
      "cellbound-3d" => Dev::Cli::TargetPlacement.new(
        target: client, placements: { PLATFORM::Linux64 => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos,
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
end

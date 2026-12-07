# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/builtins/build_command"
require "dev/cli/builtins/package_command"
require "dev/cli/builtins/release_build_command"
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
require "digest"
require "fileutils"
require "json"
require "open3"
require "pathname"
require "stringio"
require "support/lifecycle_fixtures"
require "support/release_forge_gh"
require "support/scripted_remote"
require "time"
require "tmpdir"

# The unit of a release — `dev release <version> <target>` — end to end
# through the LifecycleExecutor: a real checkout at the tag, a real build
# script, a real store in a temp data root and dev's packager under a
# real PackageCommand, the release forge a ReleaseForgeGh that keeps what
# is uploaded. The remote side of a dispatched build is the ScriptedRemote:
# the words that cross are what the test reads.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::ReleaseBuildCommandTest < Minitest::Test
  include LifecycleFixtures
  include SorbetHelper

  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config
  NOW = Time.utc(2026, 11, 6, 12, 30, 0)
  URL = "https://github.com/d3mlabs/cellbound-3d/releases/tag/v1.2.3"

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("release-build-command-"))
    @project = @root / "project"
    @project.mkpath
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/built.txt"
      echo "$DEV_TARGET" >> "#{@root}/build-runs"
    SH
    (@project / "VERSION").write("1.2.3\n")
    git("init", "-q", "-b", "main")
    git("add", ".")
    commit("one")
    @out = StringIO.new
    @ui = typed_mock(Dev::Ui)
    @gh = ReleaseForgeGh.new(root: @project)
    @remote = ScriptedRemote.new(root: @project, ui: @ui)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def git(*args)
    out, status = Open3.capture2e("git", "-C", @project.to_s, "-c", "user.name=t", "-c", "user.email=t@t", *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end

  def commit(message)
    git("commit", "-q", "--allow-empty", "-m", message)
  end

  def short_head
    git("rev-parse", "HEAD").strip[0, 12]
  end

  def build_runs
    (@root / "build-runs").file? ? (@root / "build-runs").readlines(chomp: true) : []
  end

  def client
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d", desc: "Client", platforms: [PLATFORM::Linux64], configs: [CONFIG::Development, CONFIG::Release],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
    )
  end

  def server
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d-server", desc: "Server", platforms: [PLATFORM::Linux64],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
    )
  end

  def targets
    [client, server]
  end

  def build(name)
    Dev::Lifecycle::Target.parse(name, targets)
  end

  # The release carries the client's release build only: the server is a
  # build, not a release build.
  def release_builds
    Dev::Lifecycle::ReleaseTargets.new(targets: [build("cellbound-3d-linux64-release")])
  end

  def store
    Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: targets, data_root: (@root / "data").to_s)
  end

  # Every build host-placed on a linux64 machine, so a verb dispatches
  # natively unless `--runner` forces the remote; the remote is the
  # ScriptedRemote's.
  def dispatcher
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: (@root / "no-marker").to_s), inside_container: false)
    placements = targets.to_h do |target|
      host = target.platforms.to_h { |platform| [platform, Dev::Cli::Placement::Host.new] }
      [target.name, Dev::Cli::TargetPlacement.new(declaration: target, placements: host, host_platform: PLATFORM::Linux64)]
    end
    settings = Dev::Settings.new(config_path: (@root / "config.yml").to_s, system_config_path: (@root / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(
      host_rule: host_rule, remotes: @remote.remotes, enrolled: NoneEnrolled.new, settings: settings,
    )
    Dev::Cli::TargetDispatcher.new(placements: placements, resolver: resolver)
  end

  def releases
    Dev::Lifecycle::GithubReleases.new(gh: @gh)
  end

  def facts
    Dev::Lifecycle::ReleaseFacts.new(releases:, targets:, store:, clock: -> { NOW })
  end

  def selector
    Dev::Cli::TargetSelector.new(declarations: targets)
  end

  # `build` as the role `package` makes its stage through: the builder
  # alone, as the release's packaging reads it.
  def build_role
    build = typed_mock(Dev::Cli::Builtins::BuildCommand)
    build.define_singleton_method(:make) { |target, stage, builder, context:| builder.build(target, stage) }
    build
  end

  def package
    dispatcher = self.dispatcher
    Dev::Cli::Builtins::PackageCommand.new(
      selector:, dispatcher:, listing: Dev::Cli::TargetListing.new(targets: targets, dispatcher: dispatcher),
      ports: Dev::Lifecycle::Ports.new(project_root: @project), store:, build: build_role, clock: -> { NOW }, out: @out,
    )
  end

  def command(release: release_builds)
    Dev::Cli::Builtins::ReleaseBuildCommand.new(
      release:, selector:, dispatcher:, package:, store:, out: @out,
      upload: Dev::Lifecycle::ReleaseUpload.new(releases:, facts:, store:, exports: empty_exports(targets, @project)),
    )
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: Dev::NoUi.new(out: @out), project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
  end

  def execute(verb, *words)
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, words), context:)
  end

  def forge_has_release(draft: true)
    @gh.answers(["release", "view"], with: { "url" => URL, "isDraft" => draft })
  end

  def forge_log
    @gh.calls.map do |call|
      argv = call.argv
      case argv.first(2)
      when ["release", "view"] then argv[3..4] == ["--json", "assets"] ? "assets" : "find"
      when ["release", "upload"] then "upload #{argv[3..].reject { |word| word.start_with?("--") }.map { |file| File.basename(file) }.join(" ")}"
      when ["release", "download"] then "download"
      else argv.join(" ")
      end
    end
  end

  def fact_on_forge
    JSON.parse(@gh.attached("v1.2.3").fetch("cellbound-3d-linux64-release-1.2.3.release.json"))
  end

  test "on the host: the release found, the build packaged at the tag as `package` would, the archive put on the release under its release name and the build's fact beside it" do
    Given
    forge_has_release

    When
    execute(command, "1.2.3", "cellbound-3d-release")

    Then "built once, packaged into the store, released from it; the line says so"
    build_runs == ["cellbound-3d"]
    artifact = store.artifact(build("cellbound-3d-linux64-release"))
    artifact.manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.3+#{short_head}")
    forge_log == ["find", "assets", "upload cellbound-3d-linux64-release-1.2.3.zip", "upload cellbound-3d-linux64-release-1.2.3.release.json"]
    @gh.attached("v1.2.3").fetch("cellbound-3d-linux64-release-1.2.3.zip") == artifact.archive.binread
    fact_on_forge.fetch("tag") == "v1.2.3"
    fact_on_forge.fetch("archive") == {
      "build" => "cellbound-3d-linux64-release", "name" => "cellbound-3d-linux64-release-1.2.3.zip",
      "sha256" => artifact.manifest.archive_sha256, "build_id" => "1.2.3+#{short_head}", "exports" => [],
    }
    released = store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.3"))
    (released / "cellbound-3d-linux64-release-1.2.3.zip").stat.ino == artifact.archive.stat.ino
    @out.string == "packaged cellbound-3d-linux64-release → #{artifact.archive} (1.2.3+#{short_head})\n" \
      "released cellbound-3d-linux64-release-1.2.3.zip → v1.2.3's release (1.2.3+#{short_head})\n"
  end

  test "run again on the host: the build is current so not rebuilt, its fact is on so nothing is uploaded — the unit is a probe" do
    Given
    forge_has_release
    execute(command, "1.2.3", "cellbound-3d-release")
    @gh.calls.clear
    @out.truncate(0)
    @out.rewind
    forge_has_release

    When
    execute(command, "1.2.3", "cellbound-3d-release")

    Then
    build_runs == ["cellbound-3d"]
    forge_log == ["find", "assets", "download", "assets"]
    @out.string == "build skipped: the artifact is current (1.2.3+#{short_head})\n" \
      "packaged cellbound-3d-linux64-release → #{store.artifact(build("cellbound-3d-linux64-release")).archive} (1.2.3+#{short_head})\n" \
      "cellbound-3d-linux64-release-1.2.3.zip already on v1.2.3's release (1.2.3+#{short_head})\n"
  end

  test "`--runner` sends `release <version> <target>` to the label, the build fully qualified: nothing is built, packaged or released here, and this host never asks the release forge" do
    Given
    @remote.install_workflow

    When
    execute(command, "1.2.3", "cellbound-3d-release", "--runner", "linux-pool")

    Then
    1 * @ui.print_remote_crossing(destination: "on linux-pool", workspace: ScriptedRemote::WORKSPACE)
    @remote.dispatched_verbs == "release 1.2.3 cellbound-3d-linux64-release"
    @remote.dispatched_inputs.fetch("fetch") == "false"
    build_runs.empty?
    store.artifact(build("cellbound-3d-linux64-release")).nil?
    @gh.calls.empty?
    @out.string == ""
  end

  # The forge with no release for the tag.
  def forge_has_no_release
    @gh.refuses(["release", "view"], with: "release not found")
  end

  # An uncommitted file in the checkout.
  def dirty_tree
    (@project / "wip").write("x")
  end

  test "refused before anything is built — #{what}" do
    Given
    send(given) if given

    When
    execute(command, *words)

    Then
    error = raises(error_class)
    error.message.include?(said)
    build_runs.empty?
    @gh.attached("v1.2.3").empty?

    Where
    what                                   | words                                  | given                  | error_class                                                    | said
    "no build"                             | ["1.2.3"]                              | nil                    | Dev::Cli::Builtins::ReleaseBuildCommand::ArgumentsError        | "takes a version and one target, got \"1.2.3\""
    "three words"                          | ["1.2.3", "cellbound-3d-release", "x"] | nil                    | Dev::Cli::Builtins::ReleaseBuildCommand::ArgumentsError        | "got \"1.2.3\", \"cellbound-3d-release\", \"x\""
    "a version that cannot name a tag"     | ["1.2/3", "cellbound-3d-release"]      | nil                    | Dev::Lifecycle::ReleaseTag::InvalidVersionError                | "1.2/3"
    "a build no target declares"           | ["1.2.3", "nothing"]                   | nil                    | Dev::Lifecycle::TargetPattern::UnknownTargetError | "'nothing' names no declared target"
    "a target the release does not declare" | ["1.2.3", "cellbound-3d-server"] | nil | Dev::Cli::Builtins::ReleaseBuildCommand::NotAReleaseTargetError | "cellbound-3d-server is not a release target (release.targets: cellbound-3d-linux64-release)"
    "a dirty tree"                         | ["1.2.3", "cellbound-3d-release"]      | :dirty_tree            | Dev::Lifecycle::ReleaseUpload::NotAtReleaseError               | "the tree is not clean"
    "a VERSION that is not the tag's"      | ["1.2.4", "cellbound-3d-release"]      | nil                    | Dev::Lifecycle::ReleaseUpload::NotAtReleaseError               | "VERSION reads 1.2.3, not 1.2.4"
    "a tag with no release on the forge"   | ["1.2.3", "cellbound-3d-release"]      | :forge_has_no_release  | Dev::Lifecycle::ReleaseUpload::NoReleaseError                  | "`dev release 1.2.3` creates it"
  end

  test "the verb's traits: named release, two positionals, the dispatch flags only; what `dev release <version>` runs per build" do
    Given
    verb = command

    Expect
    Dev::Cli::Builtins::ReleaseBuildCommand::NAME == "release"
    verb.category == Dev::Cli::Command::Category::Lifecycle
    verb.synopsis == "<version> <target>"
    verb.positionals.map(&:name) == ["version", "target"]
    verb.flags.map(&:name) == ["--runner", "--container"]
    verb.desc.lines.first.start_with?("Release one target at its tag")
  end
end

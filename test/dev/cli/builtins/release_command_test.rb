# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/build_dispatcher"
require "dev/cli/build_listing"
require "dev/cli/build_selector"
require "dev/cli/builtins/package_command"
require "dev/cli/builtins/release_command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/enrolled_runner_lookup"
require "dev/host_environment"
require "dev/cli/host_rule"
require "dev/lifecycle"
require "dev/cli/lifecycle_executor"
require "dev/cli/placement"
require "dev/cli/remote_dispatches"
require "dev/settings"
require "dev/cli/target_placement"
require "digest"
require "fileutils"
require "json"
require "open3"
require "pathname"
require "stringio"
require "support/answering_ui"
require "support/fake_gh"
require "time"
require "tmpdir"

# The verb end to end through the LifecycleExecutor: a real checkout with
# a bare origin (the cut pushes to it), a real build script, a real store
# in a temp data root and dev's own packagers under a real PackageCommand.
# The forge is the one boundary scripted — a FakeGh that also keeps a copy
# of what was uploaded, the way the forge would.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::ReleaseCommandTest < Minitest::Test
  include SorbetHelper

  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config
  NOW = Time.utc(2026, 11, 6, 12, 30, 0)
  URL = "https://github.com/d3mlabs/cellbound-3d/releases/tag/v1.2.0"

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  # A FakeGh that snapshots the files of a `release upload` into a kept
  # directory before the verb's temp dir goes away.
  class SnapshottingGh < FakeGh
    attr_reader :uploads

    def initialize(uploads:, root:)
      super(root:)
      @uploads = uploads
    end

    def capture(argv, stdin: nil)
      if argv.first(2) == ["release", "upload"]
        argv[3..].reject { |word| word.start_with?("--") }.each { |file| FileUtils.cp(file, @uploads / File.basename(file)) }
      end
      super
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("release-command-"))
    @project = @root / "project"
    @origin = @root / "origin.git"
    @uploads = @root / "uploads"
    @uploads.mkpath
    @project.mkpath
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/built.txt"
      echo "$DEV_TARGET" >> "#{@root}/build-runs"
    SH
    (@project / "VERSION").write("1.1.0\n")
    Open3.capture2e("git", "init", "-q", "--bare", @origin.to_s)
    git("init", "-q", "-b", "main")
    # The cut's own bump commit runs through Dev::Lifecycle::Git, which carries no identity
    # of its own — the repo must hold one, since CI runners have no global git identity.
    git("config", "user.name", "t")
    git("config", "user.email", "t@t")
    git("add", ".")
    commit("one")
    git("remote", "add", "origin", @origin.to_s)
    git("push", "-q", "-u", "origin", "main")
    @out = StringIO.new
    @gh = SnapshottingGh.new(uploads: @uploads, root: @project)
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

  def head
    git("rev-parse", "HEAD").strip
  end

  def short_head
    head[0, 12]
  end

  def build_runs
    (@root / "build-runs").file? ? (@root / "build-runs").readlines(chomp: true) : []
  end

  def origin_refs
    Open3.capture2("git", "-C", @origin.to_s, "for-each-ref", "--format=%(refname)").first.lines(chomp: true).sort
  end

  def client
    Dev::Lifecycle::Target.new(
      name: "cellbound-3d", desc: "Client", platforms: [PLATFORM::Linux64], configs: [CONFIG::Development, CONFIG::Release],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
    )
  end

  def server
    Dev::Lifecycle::Target.new(
      name: "cellbound-3d-server", desc: "Server", platforms: [PLATFORM::Linux64],
      builder: Dev::Lifecycle::BuilderSpec::Script.new(command: "sh ./build.sh"),
    )
  end

  def targets
    [client, server]
  end

  def build(name)
    Dev::Lifecycle::Build.parse(name, targets)
  end

  def release_builds
    Dev::Lifecycle::ReleaseBuilds.new(builds: [build("cellbound-3d-linux64-release"), build("cellbound-3d-server-linux64")])
  end

  def store
    Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: targets, data_root: (@root / "data").to_s)
  end

  # Every build is host-placed on a linux64 machine, so each `package`
  # dispatches natively: the remote side is wired as the resolver needs
  # it, over a forge nothing reaches.
  def dispatcher
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: (@root / "no-marker").to_s), inside_container: false)
    placements = targets.to_h do |target|
      host = target.platforms.to_h { |platform| [platform, Dev::Cli::Placement::Host.new] }
      [target.name, Dev::Cli::TargetPlacement.new(target: target, placements: host, host_platform: PLATFORM::Linux64)]
    end
    remotes = Dev::Cli::RemoteDispatches.new(
      root: @project, ui: typed_mock(Dev::Ui), out: @out, runs: Dev::Lifecycle::WorkflowRuns.new(gh: @gh),
    )
    settings = Dev::Settings.new(config_path: (@root / "config.yml").to_s, system_config_path: (@root / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(
      host_rule: host_rule, remotes: remotes, enrolled: NoneEnrolled.new, settings: settings,
    )
    Dev::Cli::BuildDispatcher.new(placements: placements, resolver: resolver)
  end

  def listing
    Dev::Cli::BuildListing.new(targets: targets, dispatcher: dispatcher)
  end

  def package
    Dev::Cli::Builtins::PackageCommand.new(
      selector: Dev::Cli::BuildSelector.new(targets: targets), dispatcher: dispatcher, listing: listing,
      ports: Dev::Lifecycle::Ports.new(project_root: @project), store: store, clock: -> { NOW }, out: @out,
    )
  end

  def command(release: release_builds, store: self.store, designates_latest: true)
    Dev::Cli::Builtins::ReleaseCommand.new(
      release:, cut: Dev::Lifecycle::ReleaseCut.new(git: Dev::Lifecycle::Git.new(root: @project)), package:, store:,
      releases: Dev::Lifecycle::GithubReleases.new(gh: @gh), listing:, clock: -> { NOW }, designates_latest:,
    )
  end

  def context(ui: Dev::NoUi.new(out: @out))
    Dev::Cli::ExecutionContext.new(ui:, project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
  end

  # `--yes` unless the test is about the confirm: NoUi has no terminal.
  def execute(verb, *words, ui: Dev::NoUi.new(out: @out), confirm: true)
    words = [*words, "--yes"] if confirm
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, words), context: context(ui:))
  end

  def forge_has_no_release
    @gh.refuses(["release", "view"], with: "release not found")
  end

  def forge_creates
    @gh.answers(["release", "create"], with: "#{URL}\n")
  end

  def forge_accepts_upload
    @gh.answers(["release", "upload"], with: "")
  end

  def forge_publishes
    @gh.answers(["release", "edit"], with: "#{URL}\n")
  end

  # The forge holds a release for the tag: a draft a failed run left, or
  # one already published.
  def forge_has_release(draft:)
    @gh.answers(["release", "view"], with: { "url" => URL, "isDraft" => draft })
  end

  # The release as the forge holds it once cut: frozen, on a repo with
  # immutable releases on, unless a test is about the warning.
  def forge_reports(tag, immutable: true)
    @gh.answers(["api", "repos/{owner}/{repo}/releases/tags/#{tag}"], with: { "immutable" => immutable, "prerelease" => false })
  end

  test "a fresh cut: bumps VERSION, tags, pushes, packages each release build at the tag, creates the release and attaches the archives" do
    Given
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v1.2.0")

    base = head

    When
    execute(command, "1.2.0")

    Then "the bump commit is HEAD, tagged, both on origin"
    (@project / "VERSION").read == "1.2.0\n"
    git("log", "-1", "--format=%s").strip == "Bump version to 1.2.0"
    git("rev-parse", "v1.2.0^{commit}").strip == head
    origin_refs == ["refs/heads/main", "refs/tags/v1.2.0"]

    # both builds ran and their artifacts are the tag's, stamped with the bumped version
    build_runs == ["cellbound-3d", "cellbound-3d-server"]
    store.artifact(build("cellbound-3d-linux64-release")).manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.0+#{short_head}")
    store.artifact(build("cellbound-3d-server-linux64")).manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.0+#{short_head}")

    # the forge was asked for the release, given a draft with the notes, then the renamed archives and release.json,
    # then the draft published — the asset list is complete when it freezes (dev#679) — then read back
    @gh.calls.map { |call| call.argv.first(3) } ==
      [["release", "view", "v1.2.0"], ["release", "create", "v1.2.0"], ["release", "upload", "v1.2.0"],
       ["release", "edit", "v1.2.0"], ["api", "repos/{owner}/{repo}/releases/tags/v1.2.0"]]
    @gh.calls[1].argv.include?("--verify-tag")
    @gh.calls[1].argv.include?("--draft")
    @gh.calls[3].argv == ["release", "edit", "v1.2.0", "--draft=false"]
    @gh.calls[1].stdin == "Release v1.2.0."
    @gh.calls[2].argv.map { |word| File.basename(word) }[3..] ==
      ["cellbound-3d-linux64-release-1.2.0.zip", "cellbound-3d-server-linux64-1.2.0.zip", "release.json", "--clobber"]

    # the uploaded archives are the store's bytes; release.json names the tag, its commit and each archive with its build id
    (@uploads / "cellbound-3d-linux64-release-1.2.0.zip").read == store.artifact(build("cellbound-3d-linux64-release")).archive.read
    manifest = Dev::Lifecycle::Manifest::Release.read(@uploads, targets: targets)
    # the assets were gathered in the store's .releases/v1.2.0/, as `deploy --release` will look for them: the
    # archives hard-linked to the slots' (one inode), release.json beside them
    released = store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.0"))
    released.children.map { |file| file.basename.to_s }.sort ==
      ["cellbound-3d-linux64-release-1.2.0.zip", "cellbound-3d-server-linux64-1.2.0.zip", "release.json"]
    (released / "cellbound-3d-linux64-release-1.2.0.zip").stat.ino == store.artifact(build("cellbound-3d-linux64-release")).archive.stat.ino
    Dev::Lifecycle::Manifest::Release.read(released, targets: targets) == manifest
    manifest.tag == "v1.2.0"
    manifest.sha == head
    manifest.archives.map(&:to_json_hash) == [
      { "build" => "cellbound-3d-linux64-release", "name" => "cellbound-3d-linux64-release-1.2.0.zip",
        "sha256" => Digest::SHA256.file((@uploads / "cellbound-3d-linux64-release-1.2.0.zip").to_s).hexdigest, "build_id" => "1.2.0+#{short_head}" },
      { "build" => "cellbound-3d-server-linux64", "name" => "cellbound-3d-server-linux64-1.2.0.zip",
        "sha256" => Digest::SHA256.file((@uploads / "cellbound-3d-server-linux64-1.2.0.zip").to_s).hexdigest, "build_id" => "1.2.0+#{short_head}" },
    ]

    # the UI (dev#514): the plan frame with the base line, then the cut's steps, the publish's, the epilogue
    @out.string.lines.first(10).join == <<~OUT
      Release: 1.1.0 → 1.2.0
      Base: main @ #{base[0, 12]} — first release, no previous tag (in sync with origin/main)
      Notes:
        Release v1.2.0.
      Steps:
        1. Bump VERSION 1.1.0 → 1.2.0
        2. Tag v1.2.0
        3. Push main + tag v1.2.0 to origin
        4. Package cellbound-3d-linux64-release, cellbound-3d-server-linux64 at the tag
        5. Create GitHub release v1.2.0 and attach 2 archives + release.json
    OUT
    @out.string.include?("Cutting v1.2.0\n✓ Bumping VERSION 1.1.0 → 1.2.0\n✓ Tagging v1.2.0\n✓ Pushing main + tag v1.2.0 to origin\n")
    @out.string.include?("Packaging cellbound-3d-linux64-release\npackaged cellbound-3d-linux64-release → ")
    @out.string.include?("✓ Packaging cellbound-3d-linux64-release\nPackaging cellbound-3d-server-linux64\npackaged cellbound-3d-server-linux64 → ")
    @out.string.include?("✓ Packaging cellbound-3d-server-linux64\nPublishing v1.2.0\n")
    @out.string.include?("Publishing v1.2.0\n✓ Writing release.json\n✓ Creating GitHub release v1.2.0\n" \
      "✓ Attaching cellbound-3d-linux64-release-1.2.0.zip, cellbound-3d-server-linux64-1.2.0.zip, release.json\n")
    @out.string.lines.last(4).join == <<~OUT
      ✓ v1.2.0 released! (#{short_head}, from main) → #{URL}
        cellbound-3d-linux64-release-1.2.0.zip (1.2.0+#{short_head})
        cellbound-3d-server-linux64-1.2.0.zip (1.2.0+#{short_head})
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
    !@out.string.include?("mutable")
  end

  test "a project with a gh channel cuts its release as not latest — `deploy gh` designates it — and the plan says so (dev#655)" do
    Given
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v1.2.0")

    When
    execute(command(designates_latest: false), "1.2.0")

    Then "the designation is withheld where the release is published — the draft's publish — not at its creation"
    @gh.calls[3].argv == ["release", "edit", "v1.2.0", "--draft=false", "--latest=false"]
    @out.string.include?("  5. Create GitHub release v1.2.0 and attach 2 archives + release.json (not latest: `deploy gh` designates it)\n")
    @out.string.lines.last == "Nothing deployed — ship it: dev deploy <channel> --release 1.2.0\n"
  end

  test "a release the forge reports mutable is warned about, naming the repository setting, before the deploy hint: no head may point at it (dev#655)" do
    Given
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v1.2.0", immutable: false)

    When
    execute(command, "1.2.0")

    Then "released all the same; the warning is the epilogue's last line but the hint"
    origin_refs == ["refs/heads/main", "refs/tags/v1.2.0"]
    @out.string.lines.last(2).join == <<~OUT
      #{CLI::UI::Glyph::WARNING.char} v1.2.0's release is mutable: its tag and assets can still change, so no head may point at it — enable immutable releases on the repository (#{Dev::Lifecycle::GithubReleases::IMMUTABLE_RELEASES_SETTING}) before the next release
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
  end

  test "a retry after the forge refused resumes the cut: nothing re-cut, the artifacts current, the existing release's assets replaced" do
    Given "a first run that cut, pushed and packaged, then lost the forge"
    forge_has_no_release
    @gh.refuses(["release", "create"], with: "HTTP 502")
    begin
      execute(command, "1.2.0")
    rescue Dev::Lifecycle::GithubReleases::ApiError
      nil
    end
    tagged = head
    @out.truncate(0)
    @out.rewind
    @gh.calls.clear
    forge_has_release(draft: false)
    forge_accepts_upload
    forge_reports("v1.2.0")

    When
    execute(command, "1.2.0")

    Then "HEAD is the one cut; the builds were not rebuilt (current at the tag); the release found, not created; upload clobbers, nothing to publish"
    head == tagged
    git("log", "--oneline").lines.size == 2
    build_runs == ["cellbound-3d", "cellbound-3d-server"]
    @gh.calls.map { |call| call.argv.first(2) } == [["release", "view"], ["release", "upload"], ["api", "repos/{owner}/{repo}/releases/tags/v1.2.0"]]
    @gh.calls[1].argv.last == "--clobber"
    @out.string.lines.first(2).join == "Resuming v1.2.0\nBase: main @ #{tagged[0, 12]} — HEAD already tagged, nothing to cut (in sync with origin/main)\n"
    @out.string.include?("  1. Push main + tag v1.2.0 to origin\n  2. Package cellbound-3d-linux64-release, cellbound-3d-server-linux64 at the tag\n")
    !@out.string.include?("Bumping")
    @out.string.include?("✓ Creating GitHub release v1.2.0\n") == false
    @out.string.include?("✓ GitHub release v1.2.0 exists — attaching to it\n")
    @out.string.include?("✓ v1.2.0 released! (#{tagged[0, 12]}, from main) → #{URL}\n")
  end

  test "a retry that finds the draft a failed run left attaches to it and publishes it (dev#679)" do
    Given "a first run that created the draft, then lost the forge on the upload"
    forge_has_no_release
    forge_creates
    @gh.refuses(["release", "upload"], with: "HTTP 502")
    begin
      execute(command, "1.2.0")
    rescue Dev::Lifecycle::GithubReleases::ApiError
      nil
    end
    @out.truncate(0)
    @out.rewind
    @gh.calls.clear
    forge_has_release(draft: true)
    forge_accepts_upload
    forge_publishes
    forge_reports("v1.2.0")

    When
    execute(command, "1.2.0")

    Then "found, attached, published — the same sequence as a fresh cut minus the create"
    @gh.calls.map { |call| call.argv.first(2) } ==
      [["release", "view"], ["release", "upload"], ["release", "edit"], ["api", "repos/{owner}/{repo}/releases/tags/v1.2.0"]]
    @out.string.include?("✓ GitHub release v1.2.0 exists as a draft — attaching to it and publishing\n")
    @out.string.include?("✓ v1.2.0 released!")
  end

  test "a retry onto a release already published and frozen fails with the fact and the remedy: the assets cannot be completed (dev#679)" do
    Given "the release published before its assets were on — the v0.9.0 shape"
    forge_has_no_release
    forge_creates
    @gh.refuses(["release", "upload"], with: "HTTP 502")
    begin
      execute(command, "1.2.0")
    rescue Dev::Lifecycle::GithubReleases::ApiError
      nil
    end
    @gh.calls.clear
    forge_has_release(draft: false)
    @gh.refuses(["release", "upload"], with: "HTTP 422: Cannot upload assets to an immutable release.")

    When
    execute(command, "1.2.0")

    Then
    error = raises(Dev::Lifecycle::GithubReleases::FrozenError)
    error.message.include?("v1.2.0 is published and immutable")
    error.message.include?("release the next version")
  end

  test "a project without a VERSION file is tagged as it is, no bump" do
    Given
    git("rm", "-q", "VERSION")
    commit("no version in source")
    before = head
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v0.1.0")

    When
    execute(command, "0.1.0")

    Then
    head == before
    git("rev-parse", "v0.1.0^{commit}").strip == before
    @out.string.lines.first == "Release: v0.1.0\n"
    @out.string.include?("  1. Tag v0.1.0\n  2. Push main + tag v0.1.0 to origin\n")
    !@out.string.include?("Bump")
    store.artifact(build("cellbound-3d-server-linux64")).manifest.build_id ==
      Dev::Lifecycle::BuildId.new("#{Dev::Lifecycle::BuildId::DEFAULT_SEMVER}+#{before[0, 12]}")
  end

  test "the base line names the previous tag and the commits since, and the checkout's drift from origin as last fetched (dev#514)" do
    Given "a tagged previous release, two commits since, one of them unpushed"
    git("tag", "v1.1.0")
    git("push", "-q", "origin", "refs/tags/v1.1.0")
    commit("fix a")
    git("push", "-q", "origin", "main")
    commit("fix b")
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v1.2.0")
    base = head

    When
    execute(command, "1.2.0")

    Then
    @out.string.lines[1] == "Base: main @ #{base[0, 12]} — 2 commits since v1.1.0 (1 ahead of origin/main, unpushed)\n"
    @out.string.lines[2..4].join == "Notes:\n  #{base[0, 7]} fix b\n  #{git("rev-parse", "HEAD~2").strip[0, 7]} fix a\n"
    @gh.calls[1].stdin == "#{base[0, 7]} fix b\n#{git("rev-parse", "HEAD~2").strip[0, 7]} fix a"
  end

  test "the confirm: without --yes the terminal is asked after the plan and a no cuts nothing; without a terminal the verb refuses and says how (dev#514): #{what}" do
    Given
    ui = AnsweringUi.new(out: @out, answer:)

    When
    execute(command, "1.2.0", ui:, confirm: false)

    Then "nothing moved; the plan was shown first"
    raises(error)
    ui.asked == ["Proceed?"]
    origin_refs == ["refs/heads/main"]
    (@project / "VERSION").read == "1.1.0\n"
    build_runs.empty?
    @out.string.lines.first == "Release: 1.1.0 → 1.2.0\n"

    Where
    what                    | answer | error
    "declined"              | false  | Dev::Cli::Builtins::ReleaseCommand::DeclinedError
    "no terminal to ask at" | nil    | Dev::Cli::Builtins::ReleaseCommand::NoTerminalError
  end

  test "a yes at the terminal is the same release as --yes" do
    Given
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v1.2.0")
    ui = AnsweringUi.new(out: @out, answer: true)

    When
    execute(command, "1.2.0", ui:, confirm: false)

    Then
    ui.asked == ["Proceed?"]
    origin_refs == ["refs/heads/main", "refs/tags/v1.2.0"]
  end

  test "a step that fails closes the frame as failed and the verb stops there, the failure its own: a refused push leaves the local cut for the retry" do
    Given "an origin that refuses pushes"
    (@origin / "hooks").mkpath
    (@origin / "hooks" / "pre-receive").write("#!/bin/sh\necho no >&2\nexit 1\n")
    (@origin / "hooks" / "pre-receive").chmod(0o755)

    When
    execute(command, "1.2.0")

    Then
    raises(Dev::Lifecycle::Git::CommandFailedError)
    @out.string.include?("✓ Tagging v1.2.0\n✗ Pushing main + tag v1.2.0 to origin\n")
    git("rev-parse", "v1.2.0^{commit}").strip == head
    build_runs.empty?
    @gh.calls.empty?
  end

  test "the flags: --yes skips the confirm" do
    Expect
    command.flags.map(&:name) == ["--yes"]
  end

  test "no version, or a bump word, releases the next version of the one in source — #{what}: 1.1.0 → #{expected} (dev#525)" do
    Given
    forge_has_no_release
    forge_creates
    forge_accepts_upload
    forge_publishes
    forge_reports("v#{expected}")

    When
    execute(command, *words)

    Then "the plan said which version the bump picked, before the confirm; the cut is that version"
    @out.string.lines.first == "Release: 1.1.0 → #{expected}\n"
    (@project / "VERSION").read == "#{expected}\n"
    origin_refs == ["refs/heads/main", "refs/tags/v#{expected}"]
    @gh.calls[1].argv.first(3) == ["release", "create", "v#{expected}"]

    Where
    what                 | words     | expected
    "nothing: the patch" | []        | "1.1.1"
    "patch"              | ["patch"] | "1.1.1"
    "minor"              | ["minor"] | "1.2.0"
    "major"              | ["major"] | "2.0.0"
  end

  test "a bump of a project that keeps no version in source is refused, naming the fix, before anything moves" do
    Given
    git("rm", "-q", "VERSION")
    commit("no version in source")

    When
    execute(command, "minor")

    Then
    error = raises(Dev::Cli::Builtins::ReleaseCommand::VersionArgumentError)
    error.message == "release has no VERSION to bump from — give the version (`dev release 1.2.0`)"
    origin_refs == ["refs/heads/main"]
    build_runs.empty?
  end

  test "a bump of a VERSION that is not major.minor.patch is the version's refusal, before anything moves" do
    Given
    (@project / "VERSION").write("3.0.0-rc.1\n")
    git("add", "VERSION")
    commit("rc")

    When
    execute(command)

    Then
    raises(Dev::Lifecycle::ProjectVersion::NotSemverError)
    origin_refs == ["refs/heads/main"]
  end

  test "release takes at most one word — a version or a bump — got two" do
    When
    execute(command, "1.2.0", "1.3.0")

    Then
    error = raises(Dev::Cli::Builtins::ReleaseCommand::VersionArgumentError)
    error.message == "release takes one version or bump (`dev release`, `dev release 1.2.0`, `dev release minor`), got \"1.2.0\", \"1.3.0\""
    build_runs.empty?
    origin_refs == ["refs/heads/main"]
  end

  test "a version that cannot name a tag is the tag's refusal, before anything moves" do
    When
    execute(command, "1.2/0")

    Then
    raises(Dev::Lifecycle::ReleaseTag::InvalidVersionError)
    origin_refs == ["refs/heads/main"]
  end

  test "a dirty tree is refused before anything moves" do
    Given
    (@project / "wip.txt").write("x")

    When
    execute(command, "1.2.0")

    Then
    raises(Dev::Lifecycle::ReleaseCut::DirtyTreeError)
    origin_refs == ["refs/heads/main"]
    build_runs.empty?
    @gh.calls.empty?
  end

  test "an artifact that is not the tag's after packaging is refused: a release attaches what was packaged here, at the tag" do
    Given "a store that answers packaging with an artifact of another commit"
    elsewhere = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: targets, data_root: (@root / "other-data").to_s)
    stale_build = build("cellbound-3d-linux64-release")
    elsewhere.dir(stale_build).mkpath
    (elsewhere.dir(stale_build) / "cellbound-3d-linux64-release.zip").write("old")
    Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(now: NOW), build: stale_build,
      state: Dev::Lifecycle::GitState.new(sha: "000000000000", dirty: false), packaged_at: NOW, builder: "script", builder_version: nil,
      build_id: Dev::Lifecycle::BuildId.new("1.1.0+000000000000"), archive: "cellbound-3d-linux64-release.zip", archive_sha256: "x",
    ).write(elsewhere.dir(stale_build))

    When
    execute(command(store: elsewhere), "1.2.0")

    Then
    error = raises(Dev::Cli::Builtins::ReleaseCommand::ArtifactNotAtTagError)
    error.message.include?("the store holds 1.1.0+000000000000")
    @gh.calls.empty?
  end

  test "the usage lists the release builds under their own heading, each with where it runs" do
    When
    rendered = command.listing

    Then
    rendered.heading == "Release builds"
    rendered.subjects.map(&:name) == ["cellbound-3d-linux64-release", "cellbound-3d-server-linux64"]
    rendered.subjects.map(&:placement).all?(Dev::Cli::Placement::Host)
  end
end

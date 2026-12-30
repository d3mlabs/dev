# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/builtins/build_command"
require "dev/cli/builtins/package_command"
require "dev/cli/builtins/release_build_command"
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
require "support/lifecycle_fixtures"
require "support/release_forge_gh"
require "time"
require "tmpdir"

# The verb over its roles: the cut is a mock whose steps are each test's
# interactions; the unit's runs go to a scripted executor that leaves on
# the forge what a host's run would (the archive, its fact — or nothing,
# or a stale fact); the forge is a ReleaseForgeGh that keeps what is
# uploaded and lists it back. No checkout on disk: VERSION is a file the
# verb reads. Two tests run the whole thing end to end — a real checkout
# with a bare origin, the real cut, the real unit packaging with a real
# build script into a real store.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::ReleaseCommandTest < Minitest::Test
  include LifecycleFixtures
  include SorbetHelper

  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config
  NOW = Time.utc(2026, 11, 6, 12, 30, 0)
  URL = "https://github.com/d3mlabs/cellbound-3d/releases/tag/v1.2.0"
  FACTS_PATH = "repos/{owner}/{repo}/releases/tags/v1.2.0"
  # The checkout's HEAD, as the mocked cut reports it.
  SHA = "9f8e7d6c5b4a39281706f5e4d3c2b1a098765432"
  SHORT = SHA[0, 12]
  TAG = Dev::Lifecycle::ReleaseTag.new("1.2.0")
  CLIENT = "cellbound-3d-linux64-release"
  SERVER = "cellbound-3d-server-linux64"

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  # Stands in for the unit run elsewhere: each run is recorded, and
  # leaves on the forge whatever the test says a host left.
  class LeavingExecutor < Dev::Cli::LifecycleExecutor
    attr_reader :runs

    def initialize(&leave)
      super()
      @runs = []
      @leave = leave
    end

    def execute(verb, args:, context:)
      @runs << args.positionals
      @leave.call(args)
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("release-command-"))
    @project = @root / "project"
    @project.mkpath
    (@project / "VERSION").write("1.1.0\n")
    @out = StringIO.new
    @gh = ReleaseForgeGh.new(root: @project)
    @cut = typed_mock(Dev::Lifecycle::ReleaseCut)
    @unit = releasing_unit
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # --- the cut's answers ---------------------------------------------------

  def bump(from, to)
    Dev::Lifecycle::ReleaseCut::VersionBump.new(from:, to:)
  end

  # A plan as the cut reads one: a fresh cut of the patch from main, in
  # sync with origin, unless the test says otherwise.
  def plan(tag: TAG, bump: bump("1.1.0", tag.version), resuming: false, previous: nil, commits: [], ahead: 0, behind: 0)
    Dev::Lifecycle::ReleaseCut::Plan.new(
      tag:, branch: "main", sha: SHA, resuming:, bump:, previous:, commits:,
      drift: Dev::Lifecycle::ReleaseCut::Drift.new(upstream: "origin/main", ahead:, behind:),
    )
  end

  # --- the unit's runs -----------------------------------------------------

  # A unit that releases: the archive uploaded, its fact recorded from a
  # clean tree at the tag — as a host's run leaves the forge.
  def releasing_unit
    LeavingExecutor.new do |args|
      version, name = args.positionals
      leave_released(Dev::Lifecycle::ReleaseTag.new(version), name, build_id: "#{version}+#{SHORT}")
    end
  end

  def leave_released(tag, name, build_id:)
    asset = "#{name}-#{tag.version}.zip"
    archive = @root / "left" / asset
    archive.dirname.mkpath
    archive.write("zip of #{name}")
    releases.upload(tag, [archive])
    facts.record(tag, Dev::Lifecycle::Manifest::Release::Archive.new(
      target: build(name), name: asset, sha256: Digest::SHA256.hexdigest(archive.read), build_id: Dev::Lifecycle::BuildId.new(build_id),
    ))
  end

  # --- the targets, the roles ----------------------------------------------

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

  def release_builds
    Dev::Lifecycle::ReleaseTargets.new(targets: [build(CLIENT), build(SERVER)])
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
      [target.name, Dev::Cli::TargetPlacement.new(declaration: target, placements: host, host_platform: PLATFORM::Linux64)]
    end
    remotes = Dev::Cli::RemoteDispatches.new(
      root: @project, ui: typed_mock(Dev::Ui), out: @out, runs: Dev::Lifecycle::WorkflowRuns.new(gh: @gh),
    )
    settings = Dev::Settings.new(config_path: (@root / "config.yml").to_s, system_config_path: (@root / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(
      host_rule: host_rule, remotes: remotes, enrolled: NoneEnrolled.new, settings: settings,
    )
    Dev::Cli::TargetDispatcher.new(placements: placements, resolver: resolver)
  end

  def listing
    Dev::Cli::TargetListing.new(targets: targets, dispatcher: dispatcher)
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
    Dev::Cli::Builtins::PackageCommand.new(
      selector:, dispatcher:, listing:, ports: Dev::Lifecycle::Ports.new(project_root: @project), store:, build: build_role,
      clock: -> { NOW }, out: @out,
    )
  end

  def unit(release: release_builds)
    Dev::Cli::Builtins::ReleaseBuildCommand.new(
      release:, selector:, dispatcher:, package:, store:, out: @out,
      upload: Dev::Lifecycle::ReleaseUpload.new(releases:, facts:, store:, exports: empty_exports(targets, @project)),
    )
  end

  def command(release: release_builds, designates_latest: true, executor: @unit, cut: @cut)
    Dev::Cli::Builtins::ReleaseCommand.new(
      release:, cut:, unit: unit(release:), releases:, facts:, listing:, designates_latest:, executor:,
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

  # --- the forge -----------------------------------------------------------

  def forge_has_no_release
    @gh.refuses(["release", "view"], with: "release not found")
  end

  def forge_creates
    @gh.answers(["release", "create"], with: "#{URL}\n")
  end

  def forge_publishes
    @gh.answers(["release", "edit"], with: "#{URL}\n")
  end

  # The forge holds a release for the tag: a draft a failed run left, or
  # one already published. Answered once per asker: the cut's own lookup,
  # then each unit's guard.
  def forge_has_release(draft:, times: 1)
    times.times { @gh.answers(["release", "view"], with: { "url" => URL, "isDraft" => draft }) }
  end

  # The release as the forge holds it once cut: frozen, on a repo with
  # immutable releases on, unless a test is about the warning.
  def forge_reports(tag, immutable: true)
    @gh.answers(["api", "repos/{owner}/{repo}/releases/tags/#{tag}"], with: { "immutable" => immutable, "prerelease" => false })
  end

  # A fresh cut's forge: no release, a draft created, each of the two
  # release builds' units finding it, the publish, the facts.
  def forge_for_fresh_cut(tag = "v1.2.0", immutable: true)
    forge_has_no_release
    forge_creates
    forge_has_release(draft: true, times: 2)
    forge_publishes
    forge_reports(tag, immutable:)
  end

  # What the verb asked the forge, one word per call, uploads by name:
  # the protocol in the order it ran.
  def forge_log
    @gh.calls.map do |call|
      argv = call.argv
      case argv.first(2)
      when ["release", "view"] then argv[3..4] == ["--json", "assets"] ? "assets" : "find"
      when ["release", "create"] then "create"
      when ["release", "upload"] then "upload #{argv[3..].reject { |word| word.start_with?("--") }.map { |file| File.basename(file) }.join(" ")}"
      when ["release", "download"] then "download"
      when ["release", "edit"] then "publish"
      else "facts"
      end
    end
  end

  # One unit as it leaves the forge: the archive uploaded, the fact
  # recorded. The real unit's guard precedes these with its lookup of
  # the release and of its own fact (`find`, `assets`).
  UNIT = ["upload %s-1.2.0.zip", "upload %s-1.2.0.release.json"].freeze
  # The publish: the release's assets, each build's fact read back,
  # release.json composed and uploaded, the draft published, the facts read.
  PUBLISH = ["assets", "assets", "download", "assets", "download", "upload release.json", "publish", "facts"].freeze
  # A retry's read before any dispatch: the release's assets, then each
  # build's fact — read back when on, its absence seen in the listing.
  FOUND_FIRST_ON = ["find", "assets", "assets", "download", "assets"].freeze
  FOUND_NONE_ON = ["find", "assets", "assets", "assets"].freeze
  # The publish after a retry that found the first build on: its entry
  # carried from that read, only the second's read back.
  PUBLISH_SECOND_READ = ["assets", "assets", "download", "upload release.json", "publish", "facts"].freeze

  def unit_log(target)
    UNIT.map { |step| format(step, target) }
  end

  def release_on_forge(tag)
    Dev::Lifecycle::Manifest::Release.from_json_hash(JSON.parse(@gh.attached(tag).fetch("release.json")), targets:)
  end

  def fact_on_forge(tag, target)
    Dev::Lifecycle::Manifest::ReleaseFact.from_json_hash(JSON.parse(@gh.attached(tag).fetch("#{target}-#{tag.delete_prefix("v")}.release.json")), targets:)
  end

  def gh_call(verb)
    @gh.calls.find { |call| call.argv.first(2) == ["release", verb] }
  end

  # --- the real checkout, for the two end-to-end tests ---------------------

  # The project as a checkout with a bare origin and a build script: the
  # cut's own bump commit runs through Dev::Lifecycle::Git, which carries
  # no identity of its own, so the repo holds one (CI runners have no
  # global git identity).
  def real_checkout
    @origin = @root / "origin.git"
    (@project / "build.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      echo "$DEV_TARGET ${DEV_PLATFORM:-} ${DEV_CONFIG:-}" > "$DEV_STAGE/built.txt"
      echo "$DEV_TARGET" >> "#{@root}/build-runs"
    SH
    Open3.capture2e("git", "init", "-q", "--bare", @origin.to_s)
    git("init", "-q", "-b", "main")
    git("config", "user.name", "t")
    git("config", "user.email", "t@t")
    git("add", ".")
    git("commit", "-q", "-m", "one")
    git("remote", "add", "origin", @origin.to_s)
    git("push", "-q", "-u", "origin", "main")
  end

  # The verb over the real cut and the real unit.
  def real_command
    command(cut: Dev::Lifecycle::ReleaseCut.new(git: Dev::Lifecycle::Git.new(root: @project)), executor: Dev::Cli::LifecycleExecutor.new)
  end

  def git(*args)
    out, status = Open3.capture2e("git", "-C", @project.to_s, "-c", "user.name=t", "-c", "user.email=t@t", *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end

  def head
    git("rev-parse", "HEAD").strip
  end

  def build_runs
    (@root / "build-runs").file? ? (@root / "build-runs").readlines(chomp: true) : []
  end

  def origin_refs
    Open3.capture2("git", "-C", @origin.to_s, "for-each-ref", "--format=%(refname)").first.lines(chomp: true).sort
  end

  test "end to end, a fresh cut: bumps VERSION, tags, pushes, drafts the release, runs the unit per release target — packaged at the tag, uploaded from there — and publishes from their facts" do
    Given "a checkout with its origin, and the forge of a fresh cut"
    real_checkout
    forge_for_fresh_cut
    base = head

    When
    execute(real_command, "1.2.0")

    Then "the bump commit is HEAD, tagged, both on origin"
    short_head = head[0, 12]
    (@project / "VERSION").read == "1.2.0\n"
    git("log", "-1", "--format=%s").strip == "Bump version to 1.2.0"
    git("rev-parse", "v1.2.0^{commit}").strip == head
    origin_refs == ["refs/heads/main", "refs/tags/v1.2.0"]

    # both builds ran and their artifacts are the tag's, stamped with the bumped version
    build_runs == ["cellbound-3d", "cellbound-3d-server"]
    store.artifact(build(CLIENT)).manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.0+#{short_head}")
    store.artifact(build(SERVER)).manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.0+#{short_head}")

    # the forge: asked for the release, given a draft with the notes; then each unit — the guard's lookup,
    # its fact looked for, the archive and the fact uploaded; then the publish, release.json composed from
    # the facts before the draft is published so the asset list a repository with immutable releases
    # freezes is the complete one (dev#679)
    forge_log == ["find", "create", "find", "assets", *unit_log(CLIENT), "find", "assets", *unit_log(SERVER), *PUBLISH]
    gh_call("create").argv.include?("--verify-tag")
    gh_call("create").argv.include?("--draft")
    gh_call("create").stdin == "Release v1.2.0."
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
    gh_call("upload").argv.last == "--clobber"

    # the release's assets are the store's bytes, each build's fact beside its archive; release.json names the
    # tag, its commit and each archive with its build id, as the facts said
    @gh.attached("v1.2.0").keys.sort == ["#{CLIENT}-1.2.0.release.json", "#{CLIENT}-1.2.0.zip", "#{SERVER}-1.2.0.release.json", "#{SERVER}-1.2.0.zip", "release.json"]
    @gh.attached("v1.2.0").fetch("#{CLIENT}-1.2.0.zip") == store.artifact(build(CLIENT)).archive.binread
    manifest = release_on_forge("v1.2.0")
    fact_on_forge("v1.2.0", CLIENT).archive.to_json_hash == manifest.archives.first.to_json_hash
    fact_on_forge("v1.2.0", SERVER).tag == "v1.2.0"
    # every build packaged here, so the store's .releases/v1.2.0/ holds the release as the forge does (dev#751): the
    # archives hard-linked to the slots' (one inode), the facts and the final release.json beside them
    released = store.release_dir(TAG)
    released.children.map { |file| file.basename.to_s }.sort == @gh.attached("v1.2.0").keys.sort
    (released / "#{CLIENT}-1.2.0.zip").stat.ino == store.artifact(build(CLIENT)).archive.stat.ino
    Dev::Lifecycle::Manifest::Release.read(released, targets: targets) == manifest
    manifest.tag == "v1.2.0"
    manifest.sha == head
    manifest.archives.map(&:to_json_hash) == [
      { "build" => CLIENT, "name" => "#{CLIENT}-1.2.0.zip",
        "sha256" => Digest::SHA256.hexdigest(@gh.attached("v1.2.0").fetch("#{CLIENT}-1.2.0.zip")), "build_id" => "1.2.0+#{short_head}",
        "exports" => [] },
      { "build" => SERVER, "name" => "#{SERVER}-1.2.0.zip",
        "sha256" => Digest::SHA256.hexdigest(@gh.attached("v1.2.0").fetch("#{SERVER}-1.2.0.zip")), "build_id" => "1.2.0+#{short_head}",
        "exports" => [] },
    ]

    # the UI (dev#514): the plan frame with the base line, then the cut's steps, the publish's, the epilogue
    @out.string.lines.first(11).join == <<~OUT
      Release: 1.1.0 → 1.2.0
      Base: main @ #{base[0, 12]} — first release, no previous tag (in sync with origin/main)
      Notes:
        Release v1.2.0.
      Steps:
        1. Bump VERSION 1.1.0 → 1.2.0
        2. Tag v1.2.0
        3. Push main + tag v1.2.0 to origin
        4. Create GitHub release v1.2.0 as a draft
        5. Release #{CLIENT}, #{SERVER} at the tag, each from the host that packages it
        6. Publish GitHub release v1.2.0 with release.json
    OUT
    @out.string.include?("Cutting v1.2.0\n✓ Bumping VERSION 1.1.0 → 1.2.0\n✓ Tagging v1.2.0\n✓ Pushing main + tag v1.2.0 to origin\n" \
      "✓ Creating GitHub release v1.2.0\nReleasing #{CLIENT} onto v1.2.0\npackaged #{CLIENT} → ")
    @out.string.include?("released #{CLIENT}-1.2.0.zip → v1.2.0's release (1.2.0+#{short_head})\n" \
      "✓ Releasing #{CLIENT} onto v1.2.0\nReleasing #{SERVER} onto v1.2.0\n")
    @out.string.include?("✓ Releasing #{SERVER} onto v1.2.0\nPublishing v1.2.0\n" \
      "✓ Reading each build's fact from v1.2.0's release\n✓ Writing release.json\n✓ Publishing GitHub release v1.2.0\n")
    @out.string.lines.last(4).join == <<~OUT
      ✓ v1.2.0 released! (#{short_head}, from main) → #{URL}
        #{CLIENT}-1.2.0.zip (1.2.0+#{short_head})
        #{SERVER}-1.2.0.zip (1.2.0+#{short_head})
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
    !@out.string.include?("mutable")
  end

  test "end to end, a bare retry after the cut landed resumes that cut, never the next patch: VERSION already reads the cut and its tag is on HEAD — #{what} (dev#901)" do
    Given "a first run that cut and pushed 1.2.0, then lost the forge on the draft"
    real_checkout
    forge_has_no_release
    @gh.refuses(["release", "create"], with: "HTTP 502")
    begin
      execute(real_command, "1.2.0")
    rescue Dev::Lifecycle::GithubReleases::ApiError
      nil
    end
    tagged = head
    @out.truncate(0)
    @out.rewind
    @gh.calls.clear
    forge_for_fresh_cut

    When
    execute(real_command, *words)

    Then "the plan resumes v1.2.0; no 1.2.1 is cut; the release goes on from the draft"
    @out.string.lines.first == "Resuming v1.2.0\n"
    head == tagged
    (@project / "VERSION").read == "1.2.0\n"
    origin_refs == ["refs/heads/main", "refs/tags/v1.2.0"]
    forge_log.first(2) == ["find", "create"]
    @out.string.include?("✓ v1.2.0 released! (#{tagged[0, 12]}, from main) → #{URL}\n")

    Where
    what      | words
    "no word" | []
    "patch"   | ["patch"]
  end

  test "a fresh cut is the cut's three steps in order, the draft, one unit per release target, the publish from their facts" do
    Given
    forge_for_fresh_cut
    fresh = plan

    When
    execute(command, "1.2.0")

    Then "the cut: planned, bumped, tagged, pushed — each once"
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA

    # the draft created with the notes; both units dispatched at the tag; the publish composed from their facts, then
    # the draft published — last, so the asset list a repository with immutable releases freezes is complete (dev#679)
    @unit.runs == [["1.2.0", CLIENT], ["1.2.0", SERVER]]
    forge_log == ["find", "create", *unit_log(CLIENT), *unit_log(SERVER), *PUBLISH]
    gh_call("create").argv.include?("--verify-tag")
    gh_call("create").argv.include?("--draft")
    gh_call("create").stdin == "Release v1.2.0."
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
    manifest = release_on_forge("v1.2.0")
    manifest.sha == SHA
    manifest.archives.map(&:name) == ["#{CLIENT}-1.2.0.zip", "#{SERVER}-1.2.0.zip"]
    manifest.archives.map(&:build_id).uniq == [Dev::Lifecycle::BuildId.new("1.2.0+#{SHORT}")]

    # the UI (dev#514): the plan frame with the base line, then the cut's steps, the publish's, the epilogue
    @out.string.lines.first(11).join == <<~OUT
      Release: 1.1.0 → 1.2.0
      Base: main @ #{SHORT} — first release, no previous tag (in sync with origin/main)
      Notes:
        Release v1.2.0.
      Steps:
        1. Bump VERSION 1.1.0 → 1.2.0
        2. Tag v1.2.0
        3. Push main + tag v1.2.0 to origin
        4. Create GitHub release v1.2.0 as a draft
        5. Release #{CLIENT}, #{SERVER} at the tag, each from the host that packages it
        6. Publish GitHub release v1.2.0 with release.json
    OUT
    @out.string.include?("Cutting v1.2.0\n✓ Bumping VERSION 1.1.0 → 1.2.0\n✓ Tagging v1.2.0\n✓ Pushing main + tag v1.2.0 to origin\n" \
      "✓ Creating GitHub release v1.2.0\nReleasing #{CLIENT} onto v1.2.0\n✓ Releasing #{CLIENT} onto v1.2.0\n" \
      "Releasing #{SERVER} onto v1.2.0\n✓ Releasing #{SERVER} onto v1.2.0\nPublishing v1.2.0\n" \
      "✓ Reading each build's fact from v1.2.0's release\n✓ Writing release.json\n✓ Publishing GitHub release v1.2.0\n")
    @out.string.lines.last(4).join == <<~OUT
      ✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}
        #{CLIENT}-1.2.0.zip (1.2.0+#{SHORT})
        #{SERVER}-1.2.0.zip (1.2.0+#{SHORT})
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
    !@out.string.include?("mutable")
  end

  test "a project with a gh channel cuts its release as not latest — `deploy gh` designates it — and the plan says so (dev#655)" do
    Given
    forge_for_fresh_cut
    fresh = plan

    When
    execute(command(designates_latest: false), "1.2.0")

    Then "the designation is withheld where the release is published — the draft's publish — not at its creation"
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false", "--latest=false"]
    @out.string.include?("  6. Publish GitHub release v1.2.0 with release.json (not latest: `deploy gh` designates it)\n")
    @out.string.lines.last == "Nothing deployed — ship it: dev deploy <channel> --release 1.2.0\n"
  end

  test "a release the forge reports mutable is warned about, naming the repository setting, before the deploy hint: no head may point at it (dev#655)" do
    Given
    forge_for_fresh_cut(immutable: false)
    fresh = plan

    When
    execute(command, "1.2.0")

    Then "released all the same; the warning is the epilogue's last line but the hint"
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
    @out.string.lines.last(2).join == <<~OUT
      #{CLI::UI::Glyph::WARNING.char} v1.2.0's release is mutable: its tag and assets can still change, so no head may point at it — enable immutable releases on the repository (#{Dev::Lifecycle::GithubReleases::IMMUTABLE_RELEASES_SETTING}) before the next release
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
  end

  test "a retry after the forge refused the draft resumes the cut: nothing re-cut, nothing was packaged before the draft, the release goes on from there" do
    Given "the cut landed and pushed; the forge holds no release"
    forge_for_fresh_cut
    landed = plan(resuming: true, bump: nil)

    When
    execute(command, "1.2.0")

    Then "the push replayed, nothing bumped or tagged; the draft created, released onto, published"
    1 * @cut.plan(TAG) >> landed
    0 * @cut.bump!
    0 * @cut.tag!
    1 * @cut.push!(landed)
    _ * @cut.sha(TAG) >> SHA
    @unit.runs == [["1.2.0", CLIENT], ["1.2.0", SERVER]]
    forge_log.first(2) == ["find", "create"]
    forge_log.last(2) == ["publish", "facts"]
    @out.string.lines.first(2).join == "Resuming v1.2.0\nBase: main @ #{SHORT} — HEAD already tagged, nothing to cut (in sync with origin/main)\n"
    @out.string.include?("  1. Push main + tag v1.2.0 to origin\n  2. Create GitHub release v1.2.0 as a draft\n")
    !@out.string.include?("Bumping")
    @out.string.include?("✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}\n")
  end

  test "a bare retry asks the cut whether the version in source is cut on HEAD: when it is, that cut is resumed, never the next patch — #{what} (dev#901)" do
    Given "VERSION reads the cut, its tag on HEAD, the forge holding no release"
    (@project / "VERSION").write("1.2.0\n")
    forge_for_fresh_cut
    landed = plan(resuming: true, bump: nil)

    When
    execute(command, *words)

    Then
    1 * @cut.cut_at_head?(TAG) >> true
    1 * @cut.plan(TAG) >> landed
    0 * @cut.bump!
    0 * @cut.tag!
    1 * @cut.push!(landed)
    _ * @cut.sha(TAG) >> SHA
    @out.string.lines.first == "Resuming v1.2.0\n"
    gh_call("create").argv.first(3) == ["release", "create", "v1.2.0"]
    @out.string.include?("✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}\n")

    Where
    what      | words
    "no word" | []
    "patch"   | ["patch"]
  end

  test "a retry that finds the draft a failed run left releases onto it — the build already on is read, not dispatched: not rebuilt, nothing uploaded again — and publishes it (dev#679)" do
    Given "the cut landed; the draft holds the first build's archive and fact from a clean tree at the tag"
    leave_released(TAG, CLIENT, build_id: "1.2.0+#{SHORT}")
    @gh.calls.clear
    forge_has_release(draft: true, times: 2)
    forge_publishes
    forge_reports("v1.2.0")
    landed = plan(resuming: true, bump: nil)

    When
    execute(command, "1.2.0")

    Then "found; the first build's fact read and its unit not dispatched, the second's unit releases; release.json composed, published"
    1 * @cut.plan(TAG) >> landed
    1 * @cut.push!(landed)
    _ * @cut.sha(TAG) >> SHA
    @unit.runs == [["1.2.0", SERVER]]
    forge_log == [*FOUND_FIRST_ON, *unit_log(SERVER), *PUBLISH_SECOND_READ]
    release_on_forge("v1.2.0").archives.map(&:target) == release_builds.targets
    release_on_forge("v1.2.0").archives.first.sha256 == Digest::SHA256.hexdigest(@gh.attached("v1.2.0").fetch("#{CLIENT}-1.2.0.zip"))
    @out.string.include?("✓ GitHub release v1.2.0 exists as a draft — releasing onto it and publishing\n")
    @out.string.include?("✓ #{CLIENT} already on v1.2.0 (1.2.0+#{SHORT}) — not dispatched\n")
    !@out.string.include?("Releasing #{CLIENT} onto")
    @out.string.include?("✓ v1.2.0 released!")
  end

  test "a retry onto a release already published on a mutable repository releases onto it: nothing to publish" do
    Given "the cut landed, the release published without its assets"
    forge_has_release(draft: false, times: 3)
    forge_reports("v1.2.0")
    landed = plan(resuming: true, bump: nil)

    When
    execute(command, "1.2.0")

    Then "found, no fact on, every unit run: the publish's protocol minus the publish"
    1 * @cut.plan(TAG) >> landed
    1 * @cut.push!(landed)
    _ * @cut.sha(TAG) >> SHA
    @unit.runs == [["1.2.0", CLIENT], ["1.2.0", SERVER]]
    forge_log.first(4) == FOUND_NONE_ON
    forge_log.last(3) == ["download", "upload release.json", "facts"]
    gh_call("edit").nil?
    @out.string.include?("✓ GitHub release v1.2.0 exists — releasing onto it\n")
    @out.string.include?("✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}\n")
  end

  test "a retry onto a release that is complete — every build on, release.json on, published — says so and writes nothing: no unit, no upload, no FrozenError" do
    Given "the cut landed and the whole release went through; HEAD still tagged, so a bare retry resumes it"
    leave_released(TAG, CLIENT, build_id: "1.2.0+#{SHORT}")
    leave_released(TAG, SERVER, build_id: "1.2.0+#{SHORT}")
    facts.release(TAG, sha: SHA, archives: [fact_on_forge("v1.2.0", CLIENT).archive, fact_on_forge("v1.2.0", SERVER).archive])
    @gh.calls.clear
    forge_has_release(draft: false)
    forge_reports("v1.2.0")
    landed = plan(resuming: true, bump: nil)

    When
    execute(command, "1.2.0")

    Then "both builds read as on, nothing dispatched, release.json read back rather than written, nothing published"
    1 * @cut.plan(TAG) >> landed
    1 * @cut.push!(landed)
    _ * @cut.sha(TAG) >> SHA
    @unit.runs == []
    forge_log.none? { |call| call.start_with?("upload") }
    gh_call("edit").nil?
    @out.string.include?("✓ #{CLIENT} already on v1.2.0 (1.2.0+#{SHORT}) — not dispatched\n")
    @out.string.include?("✓ #{SERVER} already on v1.2.0 (1.2.0+#{SHORT}) — not dispatched\n")
    @out.string.include?("✓ v1.2.0 is already released (#{SHORT}, from main) → #{URL}\n")
    @out.string.include?("  #{CLIENT}-1.2.0.zip (1.2.0+#{SHORT})\n")
    !@out.string.include?("Publishing v1.2.0")
    @out.string.include?("Nothing deployed — ship it: dev deploy <channel> --release 1.2.0\n")
  end

  test "a retry onto a release already published and frozen fails with the fact and the remedy: the assets cannot be completed (dev#679)" do
    Given "the release published before its assets were on — the v0.9.0 shape"
    forge_has_release(draft: false, times: 2)
    @gh.refuses(["release", "upload"], with: "HTTP 422: Cannot upload assets to an immutable release.")
    landed = plan(resuming: true, bump: nil)

    When
    execute(command, "1.2.0")

    Then
    1 * @cut.plan(TAG) >> landed
    1 * @cut.push!(landed)
    _ * @cut.sha(TAG) >> SHA
    error = raises(Dev::Lifecycle::GithubReleases::FrozenError)
    error.message.include?("v1.2.0 is published and immutable")
    error.message.include?("release the next version")
  end

  test "a project without a VERSION file is tagged as it is, no bump" do
    Given
    (@project / "VERSION").delete
    tag = Dev::Lifecycle::ReleaseTag.new("0.1.0")
    unversioned = plan(tag:, bump: nil)
    forge_for_fresh_cut("v0.1.0")

    When
    execute(command, "0.1.0")

    Then
    1 * @cut.plan(tag) >> unversioned
    0 * @cut.bump!
    1 * @cut.tag!(unversioned)
    1 * @cut.push!(unversioned)
    _ * @cut.sha(tag) >> SHA
    @out.string.lines.first == "Release: v0.1.0\n"
    @out.string.include?("  1. Tag v0.1.0\n  2. Push main + tag v0.1.0 to origin\n")
    !@out.string.include?("Bump")
    @unit.runs == [["0.1.0", CLIENT], ["0.1.0", SERVER]]
  end

  test "the base line names the previous tag and the commits since, and the checkout's drift from origin as last fetched (dev#514)" do
    Given "a plan read from a checkout two commits past the previous tag, one of them unpushed"
    forge_for_fresh_cut
    since = plan(previous: "v1.1.0", commits: ["b2b2b2b fix b", "a1a1a1a fix a"], ahead: 1)

    When
    execute(command, "1.2.0")

    Then "the notes are the commits, and they are the draft's body"
    1 * @cut.plan(TAG) >> since
    1 * @cut.bump!(since)
    1 * @cut.tag!(since)
    1 * @cut.push!(since)
    _ * @cut.sha(TAG) >> SHA
    @out.string.lines[1] == "Base: main @ #{SHORT} — 2 commits since v1.1.0 (1 ahead of origin/main, unpushed)\n"
    @out.string.lines[2..4].join == "Notes:\n  b2b2b2b fix b\n  a1a1a1a fix a\n"
    gh_call("create").stdin == "b2b2b2b fix b\na1a1a1a fix a"
  end

  test "the confirm: without --yes the terminal is asked after the plan and a no cuts nothing; without a terminal the verb refuses and says how (dev#514): #{what}" do
    Given
    ui = AnsweringUi.new(out: @out, answer:)

    When
    execute(command, "1.2.0", ui:, confirm: false)

    Then "nothing moved; the plan was shown first"
    1 * @cut.plan(TAG) >> plan
    0 * @cut.bump!
    0 * @cut.tag!
    0 * @cut.push!
    raises(error)
    ui.asked == ["Proceed?"]
    @unit.runs.empty?
    @gh.calls.empty?
    @out.string.lines.first == "Release: 1.1.0 → 1.2.0\n"

    Where
    what                    | answer | error
    "declined"              | false  | Dev::Cli::Builtins::ReleaseCommand::DeclinedError
    "no terminal to ask at" | nil    | Dev::Cli::Builtins::ReleaseCommand::NoTerminalError
  end

  test "a yes at the terminal is the same release as --yes" do
    Given
    forge_for_fresh_cut
    ui = AnsweringUi.new(out: @out, answer: true)
    fresh = plan

    When
    execute(command, "1.2.0", ui:, confirm: false)

    Then
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA
    ui.asked == ["Proceed?"]
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
  end

  test "a step that fails closes the frame as failed and the verb stops there, the failure its own: a refused push leaves the local cut for the retry" do
    Given "an origin that refuses the push"
    fresh = plan
    refusal = Dev::Lifecycle::Git::CommandFailedError.new("git push -q origin main failed: no")

    When
    execute(command, "1.2.0")

    Then "bumped and tagged, the push the failure; no unit run, the forge not reached"
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh) >> raises(refusal)
    raises(Dev::Lifecycle::Git::CommandFailedError)
    @out.string.include?("✓ Tagging v1.2.0\n✗ Pushing main + tag v1.2.0 to origin\n")
    @unit.runs.empty?
    @gh.calls.empty?
  end

  test "the flags: --yes skips the confirm; the unit's dispatch flags ride through, for the two-word form" do
    Expect
    command.flags.map(&:name) == ["--yes", "--runner", "--container"]
  end

  test "`dev release <version> <target>` is the unit, run as itself: nothing planned, nothing cut, nothing published" do
    When
    execute(command, "1.1.0", SERVER)

    Then "the one unit run with the two words; the cut not asked, the forge not reached by the verb"
    0 * @cut.plan
    0 * @cut.push!
    @unit.runs == [["1.1.0", SERVER]]
    gh_call("create").nil?
    gh_call("edit").nil?
    !@out.string.include?("Release")
  end

  test "the dispatch flags on the cut are refused, naming the two-word form: the cut runs here, a build runs where it is placed" do
    When
    execute(command, "1.2.0", "--container")

    Then
    0 * @cut.plan
    error = raises(Dev::Cli::Builtins::ReleaseCommand::DispatchFlagError)
    error.message == "--container applies to one target — `dev release <version> <target> --container`; the cut runs here"
  end

  test "no version, or a bump word, releases the next version of the one in source — #{what}: 1.1.0 → #{expected} (dev#525)" do
    Given
    forge_for_fresh_cut("v#{expected}")
    tag = Dev::Lifecycle::ReleaseTag.new(expected)
    bumped = plan(tag:)

    When
    execute(command, *words)

    Then "the plan said which version the bump picked, before the confirm; the cut is that version"
    1 * @cut.cut_at_head?(Dev::Lifecycle::ReleaseTag.new("1.1.0")) >> false
    1 * @cut.plan(tag) >> bumped
    1 * @cut.bump!(bumped)
    1 * @cut.tag!(bumped)
    1 * @cut.push!(bumped)
    _ * @cut.sha(tag) >> SHA
    @out.string.lines.first == "Release: 1.1.0 → #{expected}\n"
    gh_call("create").argv.first(3) == ["release", "create", "v#{expected}"]

    Where
    what                 | words     | expected
    "nothing: the patch" | []        | "1.1.1"
    "patch"              | ["patch"] | "1.1.1"
    "minor"              | ["minor"] | "1.2.0"
    "major"              | ["major"] | "2.0.0"
  end

  test "an explicit version is cut as given: the cut is not asked whether the one in source is on HEAD" do
    Given
    forge_for_fresh_cut
    fresh = plan

    When
    execute(command, "1.2.0")

    Then
    0 * @cut.cut_at_head?
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA
    gh_call("create").argv.first(3) == ["release", "create", "v1.2.0"]
  end

  test "a bump of a project that keeps no version in source is refused, naming the fix, before anything moves" do
    Given
    (@project / "VERSION").delete

    When
    execute(command, "minor")

    Then
    0 * @cut.plan
    error = raises(Dev::Cli::Builtins::ReleaseCommand::VersionArgumentError)
    error.message == "release has no VERSION to bump from — give the version (`dev release 1.2.0`)"
    @unit.runs.empty?
  end

  test "a bump of a VERSION that is not major.minor.patch is the version's refusal, before anything moves" do
    Given
    (@project / "VERSION").write("3.0.0-rc.1\n")

    When
    execute(command)

    Then
    0 * @cut.plan
    raises(Dev::Lifecycle::ProjectVersion::NotSemverError)
  end

  test "release takes one word — a version or a bump — or a version and a build: got three" do
    When
    execute(command, "1.2.0", "1.3.0", "1.4.0")

    Then
    0 * @cut.plan
    error = raises(Dev::Cli::Builtins::ReleaseCommand::VersionArgumentError)
    error.message == "release takes one version or bump (`dev release`, `dev release 1.2.0`, `dev release minor`), " \
      "or a version and one target (`dev release 1.2.0 <target>`), got \"1.2.0\", \"1.3.0\", \"1.4.0\""
    @unit.runs.empty?
  end

  test "two words whose second is no build are the build grammar's refusal, before anything moves" do
    When
    execute(command(executor: Dev::Cli::LifecycleExecutor.new), "1.2.0", "1.3.0")

    Then
    0 * @cut.plan
    raises(Dev::Lifecycle::TargetPattern::UnknownTargetError)
    @gh.calls.empty?
  end

  test "a version that cannot name a tag is the tag's refusal, before anything moves" do
    When
    execute(command, "1.2/0")

    Then
    0 * @cut.plan
    raises(Dev::Lifecycle::ReleaseTag::InvalidVersionError)
  end

  test "a dirty tree is the cut's refusal of the plan, before anything moves" do
    Given
    refusal = Dev::Lifecycle::ReleaseCut::DirtyTreeError.new("the tree is dirty")

    When
    execute(command, "1.2.0")

    Then
    1 * @cut.plan(TAG) >> raises(refusal)
    0 * @cut.bump!
    raises(Dev::Lifecycle::ReleaseCut::DirtyTreeError)
    @unit.runs.empty?
    @gh.calls.empty?
  end

  test "what the hosts left on the draft is verified before publishing — #{what}: the draft stays, nothing published (dev#744)" do
    Given "a unit that ran elsewhere and left the draft as described"
    forge_has_no_release
    forge_creates
    fresh = plan
    left = LeavingExecutor.new do |args|
      next unless records && args.positionals == ["1.2.0", CLIENT]

      facts.record(TAG, Dev::Lifecycle::Manifest::Release::Archive.new(
        target: build(CLIENT), name: "#{CLIENT}-1.2.0.zip", sha256: "x", build_id: Dev::Lifecycle::BuildId.new("1.2.0+#{SHORT}"),
      ))
    end

    When
    execute(command(executor: left), "1.2.0")

    Then
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA
    error = raises(Dev::Cli::Builtins::ReleaseCommand::NotReleasedError)
    error.message.include?(said)
    gh_call("edit").nil?
    left.runs == [["1.2.0", CLIENT], ["1.2.0", SERVER]]

    Where
    what                                        | records | said
    "a build with no fact on the release"       | false   | "it has no fact on the release"
    "a fact whose asset is not on the release"  | true    | "its fact names #{CLIENT}-1.2.0.zip, which is not among the release's assets"
  end

  test "a fact from another tree than the tag's is refused before publishing: a release carries what was packaged at its tag (dev#744)" do
    Given "a host that released the build from a stale tree"
    forge_has_no_release
    forge_creates
    fresh = plan
    stale = LeavingExecutor.new { |args| leave_released(TAG, args.positionals.last, build_id: "1.1.0+000000000000") }

    When
    execute(command(executor: stale), "1.2.0")

    Then
    1 * @cut.plan(TAG) >> fresh
    1 * @cut.bump!(fresh)
    1 * @cut.tag!(fresh)
    1 * @cut.push!(fresh)
    _ * @cut.sha(TAG) >> SHA
    error = raises(Dev::Cli::Builtins::ReleaseCommand::ArtifactNotAtTagError)
    error.message.include?("#{CLIENT} released onto v1.2.0 as 1.1.0+000000000000, not from a clean tree at #{SHORT}")
    gh_call("edit").nil?
  end

  test "the usage lists the release targets under their own heading, each with where it runs" do
    When
    rendered = command.listing

    Then
    rendered.heading == "Release targets"
    rendered.subjects.map(&:name) == [CLIENT, SERVER]
    rendered.subjects.map(&:placement).all?(Dev::Cli::Placement::Host)
  end
end

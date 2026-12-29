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

# The verb's decisions over its roles: a ReleaseCut answering the plan
# and taking each step as an interaction, the forge a ReleaseForgeGh that
# keeps what each unit uploads and lists it back (the cut reads each
# build's fact from the forge, not from the store), and the unit's runs
# handed to a UnitHost standing for whichever host packages each build.
# The project root is a real directory, since the version words read
# `VERSION` there. Two tests keep a real checkout with a bare origin,
# through the real cut and the real unit: the fresh cut end to end, and
# a refusal read from the tree.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::ReleaseCommandTest < Minitest::Test
  include LifecycleFixtures
  include SorbetHelper

  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config
  CUT = Dev::Lifecycle::ReleaseCut
  TAG = Dev::Lifecycle::ReleaseTag
  V120 = TAG.new("1.2.0")
  NOW = Time.utc(2026, 11, 6, 12, 30, 0)
  URL = "https://github.com/d3mlabs/cellbound-3d/releases/tag/v1.2.0"
  # The commit the mocked cut reads HEAD at, and tags.
  SHA = "0123456789abcdef0123456789abcdef01234567"
  SHORT = SHA[0, 12]
  IN_SYNC = CUT::Drift.new(upstream: "origin/main", ahead: 0, behind: 0)
  BUMP = CUT::VersionBump.new(from: "1.1.0", to: "1.2.0")

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  # Stands in for the unit run on whichever host packages the build:
  # records each run it is handed and leaves on the forge what the test
  # says a host left — the build's archive and its fact (a release that
  # landed), a stale fact, nothing — so the cut's read-back is exercised
  # on its own, with no build, package or store of this host's.
  class UnitHost < Dev::Cli::LifecycleExecutor
    Run = Data.define(:verb, :positionals)

    attr_reader :runs

    def initialize(&leave)
      super()
      @runs = []
      @leave = leave
    end

    def execute(verb, args:, context:)
      @runs << Run.new(verb:, positionals: args.positionals)
      @leave&.call(*args.positionals)
    end

    # @return [Array<Array<String>>] the words of each run, in order
    def words
      @runs.map(&:positionals)
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("release-command-"))
    @project = @root / "project"
    @project.mkpath
    @out = StringIO.new
    @gh = ReleaseForgeGh.new(root: @project)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # A real checkout pushed to a bare origin — VERSION at 1.1.0 and a
  # build script committed — for the two tests through the real cut.
  def real_checkout!
    @origin = @root / "origin.git"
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
    git("commit", "-q", "-m", "one")
    git("remote", "add", "origin", @origin.to_s)
    git("push", "-q", "-u", "origin", "main")
  end

  def git(*args)
    out, status = Open3.capture2e("git", "-C", @project.to_s, *args)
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
    Dev::Lifecycle::ReleaseTargets.new(targets: [build("cellbound-3d-linux64-release"), build("cellbound-3d-server-linux64")])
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

  # The real unit: `release <version> <target>` over this host's store,
  # for the tests through the real cut and the one about its parse.
  def unit
    Dev::Cli::Builtins::ReleaseBuildCommand.new(
      release: release_builds, selector:, dispatcher:, package:, store:, out: @out,
      upload: Dev::Lifecycle::ReleaseUpload.new(releases:, facts:, store:, exports: empty_exports(targets, @project)),
    )
  end

  def real_cut
    Dev::Lifecycle::ReleaseCut.new(git: Dev::Lifecycle::Git.new(root: @project))
  end

  # The verb over +cut+; by default the unit's runs go to a host that
  # releases every build it is handed.
  def command(cut:, release: release_builds, designates_latest: true, executor: releasing_host, unit: typed_mock(Dev::Cli::Builtins::ReleaseBuildCommand))
    Dev::Cli::Builtins::ReleaseCommand.new(release:, cut:, unit:, releases:, facts:, listing:, designates_latest:, executor:)
  end

  def a_plan(tag: V120, branch: "main", sha: SHA, resuming: false, bump: BUMP, previous: nil, commits: [], drift: IN_SYNC)
    CUT::Plan.new(tag:, branch:, sha:, resuming:, bump:, previous:, commits:, drift:)
  end

  def context(ui: Dev::NoUi.new(out: @out))
    Dev::Cli::ExecutionContext.new(ui:, project: Dev::Cli::ProjectContext.new(name: "cellbound-3d", root: @project))
  end

  # `--yes` unless the test is about the confirm: NoUi has no terminal.
  def execute(verb, *words, ui: Dev::NoUi.new(out: @out), confirm: true)
    words = [*words, "--yes"] if confirm
    Dev::Cli::LifecycleExecutor.new.execute(verb, args: parsed_args(verb, words), context: context(ui:))
  end

  # What a unit leaves when its release lands: the build's archive on the
  # release under its release name, and its fact naming it, stamped from
  # a clean tree at +sha+.
  def leave_released(version, name, sha: SHA)
    tag = TAG.new(version)
    archive_name = "#{name}-#{version}.zip"
    bytes = "bytes of #{name}"
    Dir.mktmpdir("release-command-host-") do |dir|
      archive = Pathname(dir) / archive_name
      archive.write(bytes)
      releases.upload(tag, [archive])
    end
    entry = Dev::Lifecycle::Manifest::Release::Archive.new(
      target: build(name), name: archive_name, sha256: Digest::SHA256.hexdigest(bytes), build_id: Dev::Lifecycle::BuildId.new("#{version}+#{sha[0, 12]}"),
    )
    facts.record(tag, entry)
  end

  # A host whose every unit run lands.
  def releasing_host
    UnitHost.new { |version, name| leave_released(version, name) }
  end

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
  # then each real unit's guard.
  def forge_has_release(draft:, times: 1)
    times.times { @gh.answers(["release", "view"], with: { "url" => URL, "isDraft" => draft }) }
  end

  # The release as the forge holds it once cut: frozen, on a repo with
  # immutable releases on, unless a test is about the warning.
  def forge_reports(tag, immutable: true)
    @gh.answers(["api", "repos/{owner}/{repo}/releases/tags/#{tag}"], with: { "immutable" => immutable, "prerelease" => false })
  end

  # A fresh cut's forge: no release, a draft created, the publish, the
  # facts — and the draft found once per real unit's guard (a UnitHost
  # asks nothing).
  def forge_for_fresh_cut(tag = "v1.2.0", immutable: true, real_units: 0)
    forge_has_no_release
    forge_creates
    forge_has_release(draft: true, times: real_units)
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

  # One real unit as it leaves the forge: the release found (the guard),
  # no fact of its own yet, the archive uploaded, the fact recorded.
  UNIT = ["find", "assets", "upload %s-1.2.0.zip", "upload %s-1.2.0.release.json"].freeze
  # One unit as a UnitHost leaves it: the archive and the fact.
  HOST_UNIT = ["upload %s-1.2.0.zip", "upload %s-1.2.0.release.json"].freeze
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

  def host_log(target)
    HOST_UNIT.map { |step| format(step, target) }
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

  test "a fresh cut through a real checkout: bumps VERSION, tags, pushes, drafts the release, runs the unit per release target — " \
       "packaged at the tag, uploaded from there — and publishes from their facts" do
    Given
    real_checkout!
    forge_for_fresh_cut(real_units: 2)
    base = head

    When
    execute(command(cut: real_cut, unit:, executor: Dev::Cli::LifecycleExecutor.new), "1.2.0")
    short_head = head[0, 12]

    Then "the bump commit is HEAD, tagged, both on origin"
    (@project / "VERSION").read == "1.2.0\n"
    git("log", "-1", "--format=%s").strip == "Bump version to 1.2.0"
    git("rev-parse", "v1.2.0^{commit}").strip == head
    origin_refs == ["refs/heads/main", "refs/tags/v1.2.0"]

    # both builds ran and their artifacts are the tag's, stamped with the bumped version
    build_runs == ["cellbound-3d", "cellbound-3d-server"]
    store.artifact(build("cellbound-3d-linux64-release")).manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.0+#{short_head}")
    store.artifact(build("cellbound-3d-server-linux64")).manifest.build_id == Dev::Lifecycle::BuildId.new("1.2.0+#{short_head}")

    # the forge: asked for the release, given a draft with the notes; then each unit — the guard's lookup,
    # its fact looked for, the archive and the fact uploaded; then the publish, release.json composed from
    # the facts before the draft is published so the asset list a repository with immutable releases
    # freezes is the complete one (dev#679)
    forge_log == ["find", "create", *unit_log("cellbound-3d-linux64-release"), *unit_log("cellbound-3d-server-linux64"), *PUBLISH]
    gh_call("create").argv.include?("--verify-tag")
    gh_call("create").argv.include?("--draft")
    gh_call("create").stdin == "Release v1.2.0."
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
    gh_call("upload").argv.last == "--clobber"

    # the release's assets are the store's bytes, each build's fact beside its archive; release.json names the
    # tag, its commit and each archive with its build id, as the facts said
    @gh.attached("v1.2.0").keys.sort == ["cellbound-3d-linux64-release-1.2.0.release.json", "cellbound-3d-linux64-release-1.2.0.zip",
                                         "cellbound-3d-server-linux64-1.2.0.release.json", "cellbound-3d-server-linux64-1.2.0.zip", "release.json"]
    @gh.attached("v1.2.0").fetch("cellbound-3d-linux64-release-1.2.0.zip") == store.artifact(build("cellbound-3d-linux64-release")).archive.binread
    manifest = release_on_forge("v1.2.0")
    fact_on_forge("v1.2.0", "cellbound-3d-linux64-release").archive.to_json_hash == manifest.archives.first.to_json_hash
    fact_on_forge("v1.2.0", "cellbound-3d-server-linux64").tag == "v1.2.0"
    # every build packaged here, so the store's .releases/v1.2.0/ holds the release as the forge does (dev#751): the
    # archives hard-linked to the slots' (one inode), the facts and the final release.json beside them
    released = store.release_dir(V120)
    released.children.map { |file| file.basename.to_s }.sort == @gh.attached("v1.2.0").keys.sort
    (released / "cellbound-3d-linux64-release-1.2.0.zip").stat.ino == store.artifact(build("cellbound-3d-linux64-release")).archive.stat.ino
    Dev::Lifecycle::Manifest::Release.read(released, targets: targets) == manifest
    manifest.tag == "v1.2.0"
    manifest.sha == head
    manifest.archives.map(&:to_json_hash) == [
      { "build" => "cellbound-3d-linux64-release", "name" => "cellbound-3d-linux64-release-1.2.0.zip",
        "sha256" => Digest::SHA256.hexdigest(@gh.attached("v1.2.0").fetch("cellbound-3d-linux64-release-1.2.0.zip")), "build_id" => "1.2.0+#{short_head}",
        "exports" => [] },
      { "build" => "cellbound-3d-server-linux64", "name" => "cellbound-3d-server-linux64-1.2.0.zip",
        "sha256" => Digest::SHA256.hexdigest(@gh.attached("v1.2.0").fetch("cellbound-3d-server-linux64-1.2.0.zip")), "build_id" => "1.2.0+#{short_head}",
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
        5. Release cellbound-3d-linux64-release, cellbound-3d-server-linux64 at the tag, each from the host that packages it
        6. Publish GitHub release v1.2.0 with release.json
    OUT
    @out.string.include?("Cutting v1.2.0\n✓ Bumping VERSION 1.1.0 → 1.2.0\n✓ Tagging v1.2.0\n✓ Pushing main + tag v1.2.0 to origin\n" \
      "✓ Creating GitHub release v1.2.0\nReleasing cellbound-3d-linux64-release onto v1.2.0\npackaged cellbound-3d-linux64-release → ")
    @out.string.include?("released cellbound-3d-linux64-release-1.2.0.zip → v1.2.0's release (1.2.0+#{short_head})\n" \
      "✓ Releasing cellbound-3d-linux64-release onto v1.2.0\nReleasing cellbound-3d-server-linux64 onto v1.2.0\n")
    @out.string.include?("✓ Releasing cellbound-3d-server-linux64 onto v1.2.0\nPublishing v1.2.0\n" \
      "✓ Reading each build's fact from v1.2.0's release\n✓ Writing release.json\n✓ Publishing GitHub release v1.2.0\n")
    @out.string.lines.last(4).join == <<~OUT
      ✓ v1.2.0 released! (#{short_head}, from main) → #{URL}
        cellbound-3d-linux64-release-1.2.0.zip (1.2.0+#{short_head})
        cellbound-3d-server-linux64-1.2.0.zip (1.2.0+#{short_head})
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
    !@out.string.include?("mutable")
  end

  test "a fresh cut is the plan shown, the cut's three steps, the draft, the unit per release target, the publish from their facts, the epilogue" do
    Given
    forge_for_fresh_cut
    cut = typed_mock(CUT)
    plan = a_plan
    host = releasing_host

    When
    execute(command(cut:, executor: host), "1.2.0")

    Then "the cut's steps each taken with the one plan; each unit run by the host; release.json composed from their facts before the publish"
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    host.words == [["1.2.0", "cellbound-3d-linux64-release"], ["1.2.0", "cellbound-3d-server-linux64"]]
    forge_log == ["find", "create", *host_log("cellbound-3d-linux64-release"), *host_log("cellbound-3d-server-linux64"), *PUBLISH]
    gh_call("create").argv.include?("--verify-tag")
    gh_call("create").argv.include?("--draft")
    gh_call("create").stdin == "Release v1.2.0."
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
    manifest = release_on_forge("v1.2.0")
    manifest.tag == "v1.2.0"
    manifest.sha == SHA
    manifest.archives.map(&:name) == ["cellbound-3d-linux64-release-1.2.0.zip", "cellbound-3d-server-linux64-1.2.0.zip"]
    manifest.archives.map(&:build_id).uniq == [Dev::Lifecycle::BuildId.new("1.2.0+#{SHORT}")]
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
        5. Release cellbound-3d-linux64-release, cellbound-3d-server-linux64 at the tag, each from the host that packages it
        6. Publish GitHub release v1.2.0 with release.json
    OUT
    @out.string.include?("Cutting v1.2.0\n✓ Bumping VERSION 1.1.0 → 1.2.0\n✓ Tagging v1.2.0\n✓ Pushing main + tag v1.2.0 to origin\n" \
      "✓ Creating GitHub release v1.2.0\nReleasing cellbound-3d-linux64-release onto v1.2.0\n✓ Releasing cellbound-3d-linux64-release onto v1.2.0\n" \
      "Releasing cellbound-3d-server-linux64 onto v1.2.0\n✓ Releasing cellbound-3d-server-linux64 onto v1.2.0\nPublishing v1.2.0\n" \
      "✓ Reading each build's fact from v1.2.0's release\n✓ Writing release.json\n✓ Publishing GitHub release v1.2.0\n")
    @out.string.lines.last(4).join == <<~OUT
      ✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}
        cellbound-3d-linux64-release-1.2.0.zip (1.2.0+#{SHORT})
        cellbound-3d-server-linux64-1.2.0.zip (1.2.0+#{SHORT})
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
    !@out.string.include?("mutable")
  end

  test "a project with a gh channel cuts its release as not latest — `deploy gh` designates it — and the plan says so (dev#655)" do
    Given
    forge_for_fresh_cut
    cut = typed_mock(CUT)
    plan = a_plan

    When
    execute(command(cut:, designates_latest: false), "1.2.0")

    Then "the designation is withheld where the release is published — the draft's publish — not at its creation"
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false", "--latest=false"]
    @out.string.include?("  6. Publish GitHub release v1.2.0 with release.json (not latest: `deploy gh` designates it)\n")
    @out.string.lines.last == "Nothing deployed — ship it: dev deploy <channel> --release 1.2.0\n"
  end

  test "a release the forge reports mutable is warned about, naming the repository setting, before the deploy hint: no head may point at it (dev#655)" do
    Given
    forge_for_fresh_cut(immutable: false)
    cut = typed_mock(CUT)
    plan = a_plan

    When
    execute(command(cut:), "1.2.0")

    Then "released all the same; the warning is the epilogue's last line but the hint"
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
    @out.string.lines.last(2).join == <<~OUT
      #{CLI::UI::Glyph::WARNING.char} v1.2.0's release is mutable: its tag and assets can still change, so no head may point at it — enable immutable releases on the repository (#{Dev::Lifecycle::GithubReleases::IMMUTABLE_RELEASES_SETTING}) before the next release
      Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
    OUT
  end

  test "a retry after the forge refused the draft resumes the cut: nothing re-cut, only the push replayed, the release goes on from the draft" do
    Given "the plan of a cut that landed: HEAD already tagged"
    forge_for_fresh_cut
    cut = typed_mock(CUT)
    plan = a_plan(resuming: true, bump: nil)

    When
    execute(command(cut:), "1.2.0")

    Then "no bump, no tag; the push; the draft created, released onto, published"
    1 * cut.plan(V120) >> plan
    0 * cut.bump!
    0 * cut.tag!
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    forge_log.first(2) == ["find", "create"]
    forge_log.last(2) == ["publish", "facts"]
    @out.string.lines.first(2).join == "Resuming v1.2.0\nBase: main @ #{SHORT} — HEAD already tagged, nothing to cut (in sync with origin/main)\n"
    @out.string.include?("  1. Push main + tag v1.2.0 to origin\n  2. Create GitHub release v1.2.0 as a draft\n")
    !@out.string.include?("Bumping")
    !@out.string.include?("Tagging")
    @out.string.include?("✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}\n")
  end

  test "a bare retry after the cut landed resumes that cut, never the next patch: VERSION already reads the cut and its tag is on HEAD — #{what} (dev#901)" do
    Given "VERSION at the cut's version, whose tag the cut reports on HEAD"
    (@project / "VERSION").write("1.2.0\n")
    forge_for_fresh_cut
    cut = typed_mock(CUT)
    plan = a_plan(resuming: true, bump: nil)

    When
    execute(command(cut:), *words)

    Then "the plan asked is v1.2.0's, not v1.2.1's; it resumes; the release goes on from the draft"
    1 * cut.cut_at_head?(V120) >> true
    1 * cut.plan(V120) >> plan
    0 * cut.plan(TAG.new("1.2.1"))
    0 * cut.bump!
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    @out.string.lines.first == "Resuming v1.2.0\n"
    forge_log.first(2) == ["find", "create"]
    @out.string.include?("✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}\n")

    Where
    what      | words
    "no word" | []
    "patch"   | ["patch"]
  end

  test "a retry that finds the draft a failed run left releases onto it — the build already on is read, not dispatched: its unit not run, nothing uploaded again — and publishes it (dev#679)" do
    Given "the draft a failed run left, the first build released onto it at the tag's commit"
    forge_has_release(draft: true)
    leave_released("1.2.0", "cellbound-3d-linux64-release")
    @gh.calls.clear
    forge_publishes
    forge_reports("v1.2.0")
    cut = typed_mock(CUT)
    plan = a_plan(resuming: true, bump: nil)
    host = releasing_host

    When
    execute(command(cut:, executor: host), "1.2.0")

    Then "found; the first build's fact read and its unit not dispatched, the second's unit run; release.json composed, published"
    1 * cut.plan(V120) >> plan
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    host.words == [["1.2.0", "cellbound-3d-server-linux64"]]
    forge_log == [*FOUND_FIRST_ON, *host_log("cellbound-3d-server-linux64"), *PUBLISH_SECOND_READ]
    release_on_forge("v1.2.0").archives.map(&:target) == release_builds.targets
    @out.string.include?("✓ GitHub release v1.2.0 exists as a draft — releasing onto it and publishing\n")
    @out.string.include?("✓ cellbound-3d-linux64-release already on v1.2.0 (1.2.0+#{SHORT}) — not dispatched\n")
    !@out.string.include?("Releasing cellbound-3d-linux64-release onto")
    @out.string.include?("✓ v1.2.0 released!")
  end

  test "a retry onto a release already published on a mutable repository releases onto it: nothing to publish" do
    Given "the cut landed, the release published without its assets"
    forge_has_release(draft: false)
    forge_reports("v1.2.0")
    cut = typed_mock(CUT)
    plan = a_plan(resuming: true, bump: nil)
    host = releasing_host

    When
    execute(command(cut:, executor: host), "1.2.0")

    Then "found, no fact on, every unit run: the publish's protocol minus the publish"
    1 * cut.plan(V120) >> plan
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    host.words == [["1.2.0", "cellbound-3d-linux64-release"], ["1.2.0", "cellbound-3d-server-linux64"]]
    forge_log.first(4) == FOUND_NONE_ON
    forge_log.last(3) == ["download", "upload release.json", "facts"]
    gh_call("edit").nil?
    @out.string.include?("✓ GitHub release v1.2.0 exists — releasing onto it\n")
    @out.string.include?("✓ v1.2.0 released! (#{SHORT}, from main) → #{URL}\n")
  end

  test "a retry onto a release already published and frozen fails with the fact and the remedy: the assets cannot be completed (dev#679)" do
    Given "the release published before its assets were on — the v0.9.0 shape — and a forge that refuses the upload"
    forge_has_release(draft: false)
    @gh.refuses(["release", "upload"], with: "HTTP 422: Cannot upload assets to an immutable release.")
    cut = typed_mock(CUT)
    plan = a_plan(resuming: true, bump: nil)

    When
    execute(command(cut:), "1.2.0")

    Then
    1 * cut.plan(V120) >> plan
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    error = raises(Dev::Lifecycle::GithubReleases::FrozenError)
    error.message.include?("v1.2.0 is published and immutable")
    error.message.include?("release the next version")
    gh_call("edit").nil?
  end

  test "a project without a VERSION file is tagged as it is: no bump step, none taken" do
    Given "a plan with no bump"
    forge_for_fresh_cut("v0.1.0")
    cut = typed_mock(CUT)
    plan = a_plan(tag: TAG.new("0.1.0"), bump: nil)

    When
    execute(command(cut:), "0.1.0")

    Then
    1 * cut.plan(TAG.new("0.1.0")) >> plan
    0 * cut.bump!
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(TAG.new("0.1.0")) >> SHA
    @out.string.lines.first == "Release: v0.1.0\n"
    @out.string.include?("  1. Tag v0.1.0\n  2. Push main + tag v0.1.0 to origin\n")
    !@out.string.include?("Bump")
    @out.string.include?("✓ v0.1.0 released! (#{SHORT}, from main)")
  end

  test "the base line names the previous tag and the commits since, and the checkout's drift from origin as last fetched; the notes are the commits (dev#514)" do
    Given "a plan from two commits since v1.1.0, one of them unpushed"
    forge_for_fresh_cut
    cut = typed_mock(CUT)
    plan = a_plan(
      previous: "v1.1.0", commits: ["abc1235 fix b", "abc1234 fix a"], drift: CUT::Drift.new(upstream: "origin/main", ahead: 1, behind: 0),
    )

    When
    execute(command(cut:), "1.2.0")

    Then
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    @out.string.lines[1] == "Base: main @ #{SHORT} — 2 commits since v1.1.0 (1 ahead of origin/main, unpushed)\n"
    @out.string.lines[2..4].join == "Notes:\n  abc1235 fix b\n  abc1234 fix a\n"
    gh_call("create").stdin == "abc1235 fix b\nabc1234 fix a"
  end

  test "the confirm: without --yes the terminal is asked after the plan and a no cuts nothing; without a terminal the verb refuses and says how (dev#514): #{what}" do
    Given
    ui = AnsweringUi.new(out: @out, answer:)
    cut = typed_mock(CUT)
    host = UnitHost.new

    When
    execute(command(cut:, executor: host), "1.2.0", ui:, confirm: false)

    Then "nothing moved; the plan was shown first"
    1 * cut.plan(V120) >> a_plan
    0 * cut.bump!
    0 * cut.tag!
    0 * cut.push!
    raises(error)
    ui.asked == ["Proceed?"]
    host.runs.empty?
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
    cut = typed_mock(CUT)
    plan = a_plan

    When
    execute(command(cut:), "1.2.0", ui:, confirm: false)

    Then
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    ui.asked == ["Proceed?"]
    gh_call("edit").argv == ["release", "edit", "v1.2.0", "--draft=false"]
  end

  test "a step that fails closes the frame as failed and the verb stops there, the failure its own: a refused push leaves the local cut for the retry" do
    Given "a push the origin refuses"
    cut = typed_mock(CUT)
    plan = a_plan
    host = UnitHost.new

    When
    execute(command(cut:, executor: host), "1.2.0")

    Then "the bump and the tag were taken, nothing after the push"
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan) >> raises(Dev::Lifecycle::Git::CommandFailedError)
    raises(Dev::Lifecycle::Git::CommandFailedError)
    @out.string.include?("✓ Tagging v1.2.0\n✗ Pushing main + tag v1.2.0 to origin\n")
    host.runs.empty?
    @gh.calls.empty?
  end

  test "the flags: --yes skips the confirm; the unit's dispatch flags ride through, for the two-word form" do
    Expect
    command(cut: typed_mock(CUT)).flags.map(&:name) == ["--yes", "--runner", "--container"]
  end

  test "`dev release <version> <target>` is the unit, run as itself through the executor: nothing of the cut's asked, nothing published" do
    Given
    cut = typed_mock(CUT)
    host = UnitHost.new
    the_unit = typed_mock(Dev::Cli::Builtins::ReleaseBuildCommand)

    When
    execute(command(cut:, executor: host, unit: the_unit), "1.1.0", "cellbound-3d-server-linux64")

    Then "the one run is the unit's, with the two words; no plan, no push"
    0 * cut.plan
    0 * cut.push!
    host.runs.map(&:verb) == [the_unit]
    host.words == [["1.1.0", "cellbound-3d-server-linux64"]]
    @gh.calls.empty?
    @out.string.empty?
  end

  test "the dispatch flags on the cut are refused, naming the two-word form: the cut runs here, a build runs where it is placed" do
    Given
    cut = typed_mock(CUT)

    When
    execute(command(cut:), "1.2.0", "--container")

    Then
    0 * cut.plan
    error = raises(Dev::Cli::Builtins::ReleaseCommand::DispatchFlagError)
    error.message == "--container applies to one target — `dev release <version> <target> --container`; the cut runs here"
    @gh.calls.empty?
  end

  test "no version, or a bump word, releases the next version of the one in source — #{what}: 1.1.0 → #{expected} (dev#525)" do
    Given "VERSION at 1.1.0, not cut on HEAD"
    (@project / "VERSION").write("1.1.0\n")
    forge_for_fresh_cut("v#{expected}")
    cut = typed_mock(CUT)
    tag = TAG.new(expected)
    plan = a_plan(tag:, bump: CUT::VersionBump.new(from: "1.1.0", to: expected))

    When
    execute(command(cut:), *words)

    Then "the plan said which version the bump picked, before the confirm; the cut is that version"
    1 * cut.cut_at_head?(TAG.new("1.1.0")) >> false
    1 * cut.plan(tag) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(tag) >> SHA
    @out.string.lines.first == "Release: 1.1.0 → #{expected}\n"
    gh_call("create").argv.first(3) == ["release", "create", "v#{expected}"]

    Where
    what                 | words     | expected
    "nothing: the patch" | []        | "1.1.1"
    "patch"              | ["patch"] | "1.1.1"
    "minor"              | ["minor"] | "1.2.0"
    "major"              | ["major"] | "2.0.0"
  end

  test "a bump of a project that keeps no version in source is refused, naming the fix, before anything moves" do
    Given
    cut = typed_mock(CUT)

    When
    execute(command(cut:), "minor")

    Then
    0 * cut.cut_at_head?
    0 * cut.plan
    error = raises(Dev::Cli::Builtins::ReleaseCommand::VersionArgumentError)
    error.message == "release has no VERSION to bump from — give the version (`dev release 1.2.0`)"
    @gh.calls.empty?
  end

  test "a bump of a VERSION that is not major.minor.patch is the version's refusal, before anything moves" do
    Given
    (@project / "VERSION").write("3.0.0-rc.1\n")
    cut = typed_mock(CUT)

    When
    execute(command(cut:))

    Then
    0 * cut.plan
    raises(Dev::Lifecycle::ProjectVersion::NotSemverError)
    @gh.calls.empty?
  end

  test "release takes one word — a version or a bump — or a version and a build: got three" do
    Given
    cut = typed_mock(CUT)
    host = UnitHost.new

    When
    execute(command(cut:, executor: host), "1.2.0", "1.3.0", "1.4.0")

    Then
    0 * cut.plan
    error = raises(Dev::Cli::Builtins::ReleaseCommand::VersionArgumentError)
    error.message == "release takes one version or bump (`dev release`, `dev release 1.2.0`, `dev release minor`), " \
      "or a version and one target (`dev release 1.2.0 <target>`), got \"1.2.0\", \"1.3.0\", \"1.4.0\""
    host.runs.empty?
    @gh.calls.empty?
  end

  test "two words whose second is no build are the build grammar's refusal — the real unit's parse — before anything moves" do
    Given
    cut = typed_mock(CUT)

    When
    execute(command(cut:, unit:, executor: Dev::Cli::LifecycleExecutor.new), "1.2.0", "1.3.0")

    Then
    0 * cut.plan
    raises(Dev::Lifecycle::TargetPattern::UnknownTargetError)
    @gh.calls.empty?
  end

  test "a version that cannot name a tag is the tag's refusal, before anything moves" do
    Given
    cut = typed_mock(CUT)

    When
    execute(command(cut:), "1.2/0")

    Then
    0 * cut.plan
    raises(Dev::Lifecycle::ReleaseTag::InvalidVersionError)
    @gh.calls.empty?
  end

  test "a dirty tree, read from a real checkout, is refused before anything moves" do
    Given
    real_checkout!
    (@project / "wip.txt").write("x")

    When
    execute(command(cut: real_cut, unit:, executor: Dev::Cli::LifecycleExecutor.new), "1.2.0")

    Then
    raises(Dev::Lifecycle::ReleaseCut::DirtyTreeError)
    origin_refs == ["refs/heads/main"]
    (@project / "VERSION").read == "1.1.0\n"
    build_runs.empty?
    @gh.calls.empty?
  end

  test "what the hosts left on the draft is verified before publishing — #{what}: the draft stays, nothing published (dev#744)" do
    Given "a unit that ran elsewhere and left the draft as described"
    forge_has_no_release
    forge_creates
    cut = typed_mock(CUT)
    plan = a_plan
    host = UnitHost.new do |version, name|
      next unless records && name == "cellbound-3d-linux64-release"

      entry = Dev::Lifecycle::Manifest::Release::Archive.new(
        target: build(name), name: "#{name}-#{version}.zip", sha256: "x", build_id: Dev::Lifecycle::BuildId.new("#{version}+#{SHORT}"),
      )
      facts.record(TAG.new(version), entry)
    end

    When
    execute(command(cut:, executor: host), "1.2.0")

    Then
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    error = raises(Dev::Cli::Builtins::ReleaseCommand::NotReleasedError)
    error.message.include?(said)
    gh_call("edit").nil?

    Where
    what                                        | records | said
    "a build with no fact on the release"       | false   | "it has no fact on the release"
    "a fact whose asset is not on the release"  | true    | "its fact names cellbound-3d-linux64-release-1.2.0.zip, which is not among the release's assets"
  end

  test "a fact from another tree than the tag's is refused before publishing: a release carries what was packaged at its tag (dev#744)" do
    Given "a host that released the build from a stale tree"
    forge_has_no_release
    forge_creates
    cut = typed_mock(CUT)
    plan = a_plan
    host = UnitHost.new { |version, name| leave_released(version, name, sha: "000000000000") }

    When
    execute(command(cut:, executor: host), "1.2.0")

    Then
    1 * cut.plan(V120) >> plan
    1 * cut.bump!(plan)
    1 * cut.tag!(plan)
    1 * cut.push!(plan)
    _ * cut.sha(V120) >> SHA
    error = raises(Dev::Cli::Builtins::ReleaseCommand::ArtifactNotAtTagError)
    error.message.include?("cellbound-3d-linux64-release released onto v1.2.0 as 1.2.0+000000000000, not from a clean tree at #{SHORT}")
    gh_call("edit").nil?
  end

  test "the usage lists the release targets under their own heading, each with where it runs" do
    When
    rendered = command(cut: typed_mock(CUT)).listing

    Then
    rendered.heading == "Release targets"
    rendered.subjects.map(&:name) == ["cellbound-3d-linux64-release", "cellbound-3d-server-linux64"]
    rendered.subjects.map(&:placement).all?(Dev::Cli::Placement::Host)
  end
end

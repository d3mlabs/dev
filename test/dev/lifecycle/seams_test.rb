# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev"
require "dev/cli/runner"
require "dev/footprint"
require "dev/shared_umask"
require "support/release_forge_gh"
require "digest"
require "fileutils"
require "json"
require "open3"
require "pathname"
require "rbconfig"
require "stringio"
require "tmpdir"

# The lifecycle composed, one happy path per verb (dev#755): build, run,
# package, release, deploy and deploy gh through the composition root over
# one fixture project (test/fixtures/lifecycle) copied into a temp checkout
# with a bare origin, a temp data root as the store, the forge behind a
# ReleaseForgeGh (a FakeGh that keeps a release's assets and lists them
# back, as the release's units and its cut read their own facts from the
# forge). Real files, real git, real tar and zip; the network is the only
# double. The fixture's scripts append one line per call to
# LIFECYCLE_SEAM_LOG, which is how a test reads what the builder, the
# launcher, the packager and the channel were handed. Two tests drive
# bin/dev itself: a project command's script calling `dev build` and
# `dev run`, the one seam with no in-process form.
#
# Each verb's refusals, flags and edge cases are its own class's tests:
# ScriptBuilderTest, ScriptLauncherTest, RunCommandTest, ArchiveTest,
# AsIsPackagerTest, ScriptPackagerTest, NonePackagerTest,
# PackageCommandTest, ReleaseCommandTest, ReleaseBuildCommandTest,
# DeployCommandTest, GhPublisherTest and BuilderTest.
transform!(RSpock::AST::Transformation)
class LifecycleSeamsTest < Minitest::Test
  extend T::Sig
  include SorbetHelper

  FIXTURE = Pathname(DEV_ROOT) / "test/fixtures/lifecycle"
  # The composition root builds for the host it is given: the same Mac
  # everywhere, so the `big` target's one platform is `macos`.
  HOST_OS = "darwin"
  REPO = "d3mlabs/seams"
  TAG = "v1.2.0"
  URL = "https://github.com/#{REPO}/releases/tag/#{TAG}".freeze
  ENV_KEYS = %w[DEV_DATA_ROOT LIFECYCLE_SEAM_LOG].freeze
  # What the fixture's release command packages, in release order.
  RELEASE_BUILDS = %w[app-release big-macos bundle tool].freeze
  RELEASE_ARCHIVES = ["app-release-1.2.0.zip", "big-macos-1.2.0.MANIFEST", "bundle-1.2.0.tar.gz", "tool-1.2.0.tar.gz"].freeze
  # The fact each build's unit leaves beside its assets.
  RELEASE_FACTS = RELEASE_BUILDS.map { |target| "#{target}-1.2.0.release.json" }.freeze

  def setup
    super
    @original_env = ENV.slice(*ENV_KEYS)
    # bin/dev's umask, applied before the composition root is built: the
    # store is shared between the agent and the humans in its group.
    @original_umask = File.umask(Dev::SharedUmask::UMASK)
    # The physical path: a stage's path is compared with what a script
    # reports, and a symlinked tmpdir would differ.
    @root = Pathname(File.realpath(Dir.mktmpdir("lifecycle-seams-")))
    @project = @root / "project"
    @log = @root / "seam.log"
    @out = StringIO.new
    @gh = ReleaseForgeGh.new(root: @project)
    FileUtils.cp_r(FIXTURE, @project)
    init_checkout
    ENV["DEV_DATA_ROOT"] = (@root / "data").to_s
    ENV["LIFECYCLE_SEAM_LOG"] = @log.to_s
  end

  def teardown
    File.umask(@original_umask)
    ENV_KEYS.each { |name| @original_env.key?(name) ? ENV[name] = @original_env[name] : ENV.delete(name) }
    FileUtils.chmod_R("u+w", @root, force: true)
    FileUtils.rm_rf(@root)
    super
  end

  # --- checkout → builder → stage -----------------------------------------

  test "build: the builder is handed the build's axes — the platform the composition root's host chose — and an empty stage, and runs from the repo root" do
    When
    dev("build", "big-macos")

    Then "one builder run, its contract as the declaration's axes say"
    builder_runs == ["build target=big platform=macos config=unset cwd=#{@project} stage_entries=0 outer=unset"]
    @out.string.include?("built big-macos → #{stage("big-macos")}\n")
    children(stage("big-macos")) == ["blob.bin"]
  end

  # --- stage → launcher ---------------------------------------------------

  test "run: the builder is handed the build's axes and an empty stage, then the launcher the same axes and the stage it filled, from the repo root under the project's activation, with the words after `--` whole" do
    When
    dev("run", "app-dev", "--", "--fast", "two words", "a,b", "")

    Then "one builder run then one launcher run, the stage the builder filled, each word one word; the verb reports the run alone"
    builder_runs == ["build target=app platform=unset config=dev cwd=#{@project} stage_entries=0 outer=unset"]
    launcher_runs == ["run target=app platform=unset config=dev stage=#{stage("app-dev")} cwd=#{@project} outer=unset args=[--fast][two words][a,b][]"]
    @out.string.include?("ran app-dev (sh ./bin/run.sh)\n")
    !@out.string.include?("built app-dev")
  end

  # --- stage → packager → archive -----------------------------------------

  test "package: the archive is exactly the stage — directories, modes and symlinks kept — and build-id.json records the tree, the builder and the archive's digest" do
    Given "a clean checkout"
    sha = head

    When
    dev("package", "app-release")

    Then "unzipped, the archive is the stage, entry for entry"
    archive = artifact_dir("app-release") / "app-release.zip"
    unzipped = unzip(archive)
    tree(unzipped) == tree(stage("app-release"))
    tree(unzipped) == ["app", "bin", "bin/app", "share", "share/README.md"]
    (unzipped / "app").symlink?
    (unzipped / "app").readlink.to_s == "bin/app"
    (unzipped / "bin/app").stat.mode & 0o111 == 0o111
    (unzipped / "share/README.md").read == (@project / "README.md").read

    # The stamp names the build, the commit it was built at, a clean tree, the builder form and the archive by name and digest
    stamp = JSON.parse((artifact_dir("app-release") / "build-id.json").read)
    stamp.slice("build", "sha", "dirty", "builder", "build_id", "archive", "archive_sha256") == {
      "build" => "app-release", "sha" => sha[0, 12], "dirty" => false, "builder" => "script",
      "build_id" => "1.1.0+#{sha[0, 12]}", "archive" => "app-release.zip", "archive_sha256" => Digest::SHA256.file(archive).hexdigest
    }
    @out.string.include?("packaged app-release → #{archive} (1.1.0+#{sha[0, 12]})\n")
  end

  # --- archive + tag → release --------------------------------------------

  test "release: bumps VERSION in a commit, tags it, runs the unit per release target at the tag — the assets and the build's fact uploaded from the host that packaged — lays the release out under .releases/<tag>/ with versioned names and digests, publishes release.json composed from the facts, and everything it wrote is the group's" do
    Given "a forge with no release for the tag"
    forge_has_no_release
    forge_creates
    forge_has_release(draft: true, times: RELEASE_BUILDS.size)
    forge_publishes
    forge_reports(immutable: true)

    When
    dev("release", "1.2.0", "--yes")

    Then "VERSION bumped in one commit, tagged, pushed with the tag"
    (@project / "VERSION").read == "1.2.0\n"
    git("log", "--format=%s", "-1").strip == "Bump version to 1.2.0"
    git("rev-parse", "#{TAG}^{commit}").strip == head
    git("ls-remote", "--tags", "origin").include?("refs/tags/#{TAG}")

    # Each release build was built once, at the tag
    builder_runs.map { |line| line[/target=(\S+)/, 1] } == %w[app big bundle tool]
    JSON.parse((artifact_dir("app-release") / "build-id.json").read).fetch("sha") == head[0, 12]

    # The release directory: the archives under versioned names, the split's parts beside its MANIFEST, each build's fact, release.json recording each by name and digest
    release_dir = @root / "data/artifacts/seams/.releases/#{TAG}"
    parts = children(artifact_dir("big-macos")).grep(/\.tar\.zst\.\d\d\z/).map { |name| name.sub("big-macos.", "big-macos-1.2.0.") }
    children(release_dir) == (RELEASE_ARCHIVES + parts + RELEASE_FACTS + ["release.json"]).sort
    release = JSON.parse((release_dir / "release.json").read)
    release.values_at("tag", "sha") == [TAG, head]
    release.fetch("archives").map { |entry| entry.values_at("build", "name") } ==
      [["app-release", RELEASE_ARCHIVES[0]], ["big-macos", RELEASE_ARCHIVES[1]], ["bundle", RELEASE_ARCHIVES[2]], ["tool", RELEASE_ARCHIVES[3]]]
    release.fetch("archives").all? { |entry| Digest::SHA256.file(release_dir / entry.fetch("name")).hexdigest == entry.fetch("sha256") }
    release.fetch("archives").all? { |entry| entry.fetch("build_id") == "1.2.0+#{head[0, 12]}" }

    # The forge was asked in order: is there a release, create it; per build, its unit — the release found, no fact of
    # its own yet, its assets then its fact uploaded; then the publish — the assets, each fact read back, release.json
    # uploaded, the draft published, the release reported
    forge_log == ["find", "create", *RELEASE_BUILDS.flat_map { |target| ["find", "assets", "upload", "upload #{target}-1.2.0.release.json"] },
                  "assets", *RELEASE_BUILDS.flat_map { ["assets", "download"] }, "upload release.json", "publish", "facts"]
    uploaded = uploads.flatten
    uploaded.sort == children(release_dir)
    uploaded.values_at(*RELEASE_ARCHIVES.map { |name| uploaded.index(name) }.sort) == RELEASE_ARCHIVES
    @gh.assets(TAG).keys.sort == children(release_dir)
    facts = RELEASE_FACTS.map { |name| JSON.parse(@gh.assets(TAG).fetch(name)) }
    facts.map { |fact| fact.fetch("archive") } == release.fetch("archives")
    facts.map { |fact| fact.fetch("tag") }.uniq == [TAG]
    @out.string.include?("✓ #{TAG} released!")

    # Two writers share the store: the stage's directories carry setgid and the group's rwx, its files and what
    # dev wrote beside them — the archive, the stamp, the release directory — the group's rw
    stage_directories = Pathname.glob(stage("app-release") / "**/").select { |path| path.lstat.directory? } << stage("app-release")
    stage_files = Pathname.glob(stage("app-release") / "**/*").select { |path| path.lstat.file? }
    written = [artifact_dir("app-release") / "app-release.zip", artifact_dir("app-release") / "build-id.json"] + release_dir.children
    stage_directories.all? { |dir| dir.stat.mode & 0o2070 == 0o2070 }
    stage_files.all? { |file| file.stat.mode & 0o060 == 0o060 }
    written.all? { |file| file.stat.mode & 0o060 == 0o060 }
    [release_dir, release_dir.dirname, artifact_dir("app-release")].all? { |dir| dir.stat.mode & 0o070 == 0o070 }
  end

  # --- release → deploy ---------------------------------------------------

  test "deploy --release from a fresh store: release.json and the selected archive are downloaded, verified against their digests, and shipped on the live track by the channel's script; the deployment is recorded at the tag" do
    Given "a release cut from this checkout, and a store that has never seen it"
    cut_release
    fresh_store!
    forge_has_release
    forge_records(10)

    When
    dev("deploy", "staging", "--release", "1.2.0")

    Then "downloaded: the manifest, then the one archive the channel ships — nothing else"
    @gh.downloaded(TAG) == [["release.json"], ["app-release-1.2.0.zip"]]
    release_dir = @root / "data2/artifacts/seams/.releases/#{TAG}"
    children(release_dir) == ["app-release-1.2.0.zip", "release.json"]

    # Shipped from the release directory on the live track, under the release's version
    shipments.last == "ship channel=staging track=live build=app-release artifact=#{release_dir / "app-release-1.2.0.zip"} " \
      "sha256=#{Digest::SHA256.file(release_dir / "app-release-1.2.0.zip").hexdigest} sha=#{head[0, 12]} release=1.2.0 dirty=unset"
    deployment, status = @gh.posted
    deployment.slice("ref", "payload") == { "ref" => TAG, "payload" => { "schema" => 1, "track" => "live", "builds" => [{ "build" => "app-release", "build_id" => "1.2.0+#{head[0, 12]}" }] } }
    status.fetch("state") == "success"
  end

  test "deploy gh --release: the series head v<major> is moved to the release's commit and the release designated latest; the deployment is recorded at the tag" do
    Given "a cut release the forge reports immutable, no series head yet, no latest"
    cut_release
    forge_has_release
    forge_reports(immutable: true)
    @gh.answers(["api", "--paginate", "repos/{owner}/{repo}/git/matching-refs/tags/v", "--jq", ".[]"],
      with: "#{JSON.generate({ "ref" => "refs/tags/#{TAG}", "object" => { "type" => "commit", "sha" => head } })}\n")
    @gh.refuses(["release", "view", "--json", "tagName"], with: "release not found")
    @gh.answers(["api", "-X", "POST", "--input", "-", "repos/{owner}/{repo}/git/refs"], with: {})
    forge_designates_latest
    forge_records(11)

    When
    dev("deploy", "gh", "--release", "1.2.0")

    Then "the publisher the runner built over this checkout is the forge's double"
    (1.._) * Dev::Lifecycle::Gh.new(root: @project) >> @gh

    # v1 created at the tag's commit, the release made latest, the deploy recorded at the tag
    @gh.posted.include?({ "ref" => "refs/tags/v1", "sha" => head })
    @gh.calls.map(&:argv).include?(["release", "edit", TAG, "--latest"])
    @gh.posted.find { |body| body.key?("environment") }.slice("ref", "environment") == { "ref" => TAG, "environment" => "gh" }
    @out.string.include?("✓ gh deployed!")
  end

  # --- a project's script calling dev: the entrypoint itself --------------

  test "a project command's script calling `dev build` places the build where the outer verb would, through one dispatch, under the outer command's environment and activation" do
    Given "the real entrypoint on PATH, the test harness's guards lifted for the child (a real dev run reads its host)"
    env = entrypoint_env

    When "the project's check command runs, as a terminal would run it"
    out, err, status = Open3.capture3(env, "sh", File.join(DEV_ROOT, "bin/dev"), "check", chdir: @project.to_s)

    Then "one builder run, in the outer command's environment, from the project root, into the host's store"
    status.success?
    err.empty?
    builder_runs == ["build target=app platform=unset config=dev cwd=#{@project} stage_entries=0 outer=check"]
    out.include?("built app-dev → #{@root / "data/artifacts/seams/app-dev/stage"}\n")
    (@root / "data/artifacts/seams/app-dev/stage/bin/app").file?

    # No second dispatch: nothing crossed to another environment
    out.lines.none? { |line| line.start_with?(Dev::Ui::CROSSING_PREFIX) }
  end

  test "a project command's script calling `dev run` composes: one placement decision for the build and the run, no second dispatch, the env contract intact, the words after `--` whole, the run's status the command's" do
    Given "the real entrypoint on PATH, the test harness's guards lifted for the child"
    env = entrypoint_env
    stage = @root / "data/artifacts/seams/app-dev/stage"

    When "the project's test command runs, as a terminal would run it"
    out, err, status = Open3.capture3(env, "sh", File.join(DEV_ROOT, "bin/dev"), "test", chdir: @project.to_s)

    Then "one builder run and one launcher run, both in the outer command's environment, from the project root; the launched program's output is the command's"
    status.success?
    err.empty?
    builder_runs == ["build target=app platform=unset config=dev cwd=#{@project} stage_entries=0 outer=test"]
    launcher_runs == ["run target=app platform=unset config=dev stage=#{stage} cwd=#{@project} outer=test args=[--fast][two words]"]
    out.include?("app dev\n")
    out.include?("ran app-dev (sh ./bin/run.sh)\n")

    # No second dispatch: nothing crossed to another environment
    out.lines.none? { |line| line.start_with?(Dev::Ui::CROSSING_PREFIX) }
  end

  private

  # The environment a terminal hands bin/dev in the project: dev's own
  # entrypoint first on PATH, the store and the log where the test reads
  # them, the harness's guards lifted. The inner `shadowenv exec --dir
  # <project>` would otherwise undo this process's activation of dev's own
  # checkout, where the gems are.
  #
  # @return [Hash{String => String, nil}]
  def entrypoint_env
    {
      "PATH" => "#{File.join(DEV_ROOT, "bin")}:#{File.dirname(RbConfig.ruby)}:#{ENV.fetch("PATH")}",
      "DEV_DATA_ROOT" => (@root / "data").to_s,
      "LIFECYCLE_SEAM_LOG" => @log.to_s,
      Dev::HostProbeGuard::ENV_VAR => nil,
      Dev::ProvisioningGuard::ENV_VAR => nil,
      "__shadowenv_data" => nil,
      "CI" => nil,
      "CLICOLOR_FORCE" => nil,
    }
  end

  # --- the checkout -------------------------------------------------------

  # Make the copied fixture a checkout with one commit and a bare origin it
  # tracks: release pushes to it, deploy records the checkout's commit.
  # The checkout ignores what dev materializes into it (Footprint, as
  # `dev up` leaves every adopting repo): a verb's install trusts the
  # project's shadowenv, which writes under `.shadowenv.d/`, and a tree
  # that dirties is one `package` and `release` read as unclean.
  #
  # @return [void]
  def init_checkout
    (@project / Dev::Footprint::Gitignore::FILENAME).write("#{Dev::Footprint::MANAGED_PATHS.join("\n")}\n")
    origin = @root / "origin.git"
    system("git", "init", "-q", "--bare", origin.to_s, exception: true)
    git("init", "-q", "-b", "main")
    git("config", "user.name", "t")
    git("config", "user.email", "t@t")
    git("add", ".")
    git("commit", "-q", "-m", "one")
    git("remote", "add", "origin", origin.to_s)
    git("push", "-q", "-u", "origin", "main")
  end

  # @param args [Array<String>]
  # @return [String] what git printed
  # @raise [RuntimeError] a git that failed
  def git(*args)
    out, status = Open3.capture2e("git", "-C", @project.to_s, "-c", "user.name=t", "-c", "user.email=t@t", *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end

  # @return [String] HEAD's full sha
  def head
    git("rev-parse", "HEAD").strip
  end

  # --- the verbs ----------------------------------------------------------

  # The composition root over the checkout, as bin/dev builds it: the
  # forge's ledger and archive are the double. One per store, since the
  # ledger resolves the repository once per instance.
  #
  # @return [Dev::Cli::Runner]
  def runner
    @runner ||= begin
      @gh.resolving(REPO)
      Dev::Cli::Runner.new(
        dev_yaml_path: @project / "dev.yml", ui: Dev::NoUi.new(out: @out), out: @out, host_os: HOST_OS,
        deployments_factory: ->(_root) { Dev::Lifecycle::GithubDeployments.new(gh: @gh) },
        releases_factory: ->(_root) { Dev::Lifecycle::GithubReleases.new(gh: @gh) },
      )
    end
  end

  # Run one verb through the entrypoint's composition root. The scripts
  # it spawns write to the process's own streams — the operator's terminal,
  # in use — so those are captured for the run: what the fixture's scripts
  # print is the verb's output, not the suite's (dev#828).
  #
  # @param argv [Array<String>]
  # @return [void]
  def dev(*argv)
    capture_subprocess_io { runner.run(argv) }
  end

  # A second, empty store: what a machine that never built the release has.
  #
  # @return [void]
  def fresh_store!
    ENV["DEV_DATA_ROOT"] = (@root / "data2").to_s
    @runner = nil
  end

  # Cut v1.2.0 from the checkout, the forge accepting everything; the calls
  # and the output cleared so a test reads only its own verb's.
  #
  # @return [void]
  def cut_release
    forge_has_no_release
    forge_creates
    forge_has_release(draft: true, times: RELEASE_BUILDS.size)
    forge_publishes
    forge_reports(immutable: true)
    dev("release", "1.2.0", "--yes")
    @gh.calls.clear
    @out.truncate(0)
    @out.rewind
  end

  # --- the forge ----------------------------------------------------------

  def forge_has_no_release
    @gh.refuses(["release", "view", TAG], with: "release not found")
  end

  # The forge holds the tag's release — a draft the cut made, or one
  # published. Answered once per asker: the cut's own lookup, each unit's.
  #
  # @param draft [Boolean]
  # @param times [Integer] how many lookups it answers
  def forge_has_release(draft: false, times: 1)
    times.times { @gh.answers(["release", "view", TAG, "--json", "url,isDraft"], with: { "url" => URL, "isDraft" => draft }) }
  end

  def forge_creates
    @gh.answers(["release", "create"], with: "#{URL}\n")
  end

  def forge_publishes
    @gh.answers(["release", "edit", TAG, "--draft=false"], with: "#{URL}\n")
  end

  # The release made the series' latest (`deploy gh`).
  def forge_designates_latest
    @gh.answers(["release", "edit", TAG, "--latest"], with: "")
  end

  # @param immutable [Boolean] what the forge says of the release once cut
  def forge_reports(immutable:)
    @gh.answers(["api", "repos/{owner}/{repo}/releases/tags/#{TAG}"], with: { "immutable" => immutable, "prerelease" => false })
  end

  # What the release verbs asked the forge, one word per call — uploads of
  # a manifest by its name, of archives bare — in the order they ran.
  #
  # @return [Array<String>]
  def forge_log
    @gh.calls.map do |call|
      argv = call.argv
      case argv.first(2)
      when ["release", "view"] then argv[3..4] == ["--json", "assets"] ? "assets" : "find"
      when ["release", "create"] then "create"
      when ["release", "upload"] then uploaded_json(argv)&.then { |name| "upload #{name}" } || "upload"
      when ["release", "download"] then "download"
      when ["release", "edit"] then "publish"
      else "facts"
      end
    end
  end

  # @param argv [Array<String>] a `release upload`
  # @return [String, nil] the one manifest it uploaded, when it uploaded only that
  def uploaded_json(argv)
    files = argv.drop(3).reject { |word| word.start_with?("--") }.map { |path| File.basename(path) }
    files.first if files.size == 1 && files.first.end_with?(".json")
  end

  # @return [Array<Array<String>>] the files of each `release upload`, by name, in call order
  def uploads
    @gh.calls.select { |call| call.argv.first(2) == ["release", "upload"] }
      .map { |call| call.argv.drop(3).reject { |word| word.start_with?("--") }.map { |path| File.basename(path) } }
  end

  # The ledger accepts one deployment and its status.
  #
  # @param id [Integer] the deployment's number
  def forge_records(id)
    @gh.answers(["api", "-X", "POST", "--input", "-", "repos/#{REPO}/deployments"], with: { "id" => id, "created_at" => "2026-11-05T17:02:11Z" })
    @gh.answers(["api", "-X", "POST", "--input", "-", "repos/#{REPO}/deployments/#{id}/statuses"], with: { "state" => "success" })
  end

  # --- the store ----------------------------------------------------------

  # @param target [String]
  # @return [Pathname]
  def artifact_dir(target)
    Pathname(ENV.fetch("DEV_DATA_ROOT")) / "artifacts/seams" / target
  end

  # @param target [String]
  # @return [Pathname]
  def stage(target)
    artifact_dir(target) / "stage"
  end

  # @param dir [Pathname]
  # @return [Array<String>] the entries' names, sorted
  def children(dir)
    dir.children.map { |child| child.basename.to_s }.sort
  end

  # @param dir [Pathname]
  # @return [Array<String>] every path beneath, relative, sorted
  def tree(dir)
    Pathname.glob("**/*", File::FNM_DOTMATCH, base: dir).map(&:to_s).reject { |path| path.end_with?(".") }.sort
  end

  # --- the scripts' log ---------------------------------------------------

  # @return [Array<String>] the fixture scripts' lines, in call order
  def seam_log
    @log.exist? ? @log.read.lines(chomp: true) : []
  end

  def builder_runs
    seam_log.grep(/\Abuild /)
  end

  def launcher_runs
    seam_log.grep(/\Arun /)
  end

  def shipments
    seam_log.grep(/\Aship /)
  end

  # --- the archive, read back by the real tool ----------------------------

  # @param archive [Pathname] a zip
  # @return [Pathname] a directory holding its contents
  def unzip(archive)
    into = @root / "unzipped"
    into.mkpath
    system("unzip", "-q", archive.to_s, "-d", into.to_s, exception: true)
    into
  end
end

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

# The lifecycle's seams, each driven through the verb that crosses it
# (dev#755): one fixture project (test/fixtures/lifecycle) copied into a
# temp checkout with a bare origin, a temp data root as the store, the
# forge behind a ReleaseForgeGh (a FakeGh that keeps a release's assets
# and lists them back, as the release's units and its cut read their own
# facts from the forge). Real files, real git, real tar and zip; the
# network is the only double. The fixture's scripts append one line per call to
# LIFECYCLE_SEAM_LOG, which is how a test reads what the builder, the
# launcher, the packager and the channel were handed.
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
  ENV_KEYS = %w[DEV_DATA_ROOT LIFECYCLE_SEAM_LOG LIFECYCLE_SEAM_FAIL].freeze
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
    ENV.delete("LIFECYCLE_SEAM_FAIL")
  end

  def teardown
    File.umask(@original_umask)
    ENV_KEYS.each { |name| @original_env.key?(name) ? ENV[name] = @original_env[name] : ENV.delete(name) }
    FileUtils.chmod_R("u+w", @root, force: true)
    FileUtils.rm_rf(@root)
    super
  end

  # --- checkout → builder --------------------------------------------------

  test "the builder is handed the build's axes — DEV_TARGET, DEV_PLATFORM, DEV_CONFIG set per axis the target declares, unset otherwise — an empty stage, and runs from the repo root: #{name}" do
    When
    dev("build", name)

    Then "one builder run, its contract as the declaration's axes say"
    builder_runs == ["build target=#{declared} platform=#{platform} config=#{config} cwd=#{@project} stage_entries=0 outer=unset"]
    @out.string.include?("built #{name} → #{stage(name)}\n")

    Where
    name          | declared | platform | config
    "app-dev"     | "app"    | "unset"  | "dev"
    "app-release" | "app"    | "unset"  | "release"
    "big-macos"   | "big"    | "macos"  | "unset"
    "bundle"      | "bundle" | "unset"  | "unset"
    "probe"       | "probe"  | "unset"  | "unset"
  end

  test "the stage is empty on entry: what a previous build or a stray write left there is removed before the builder runs" do
    Given "a stage holding a previous build and a file nobody's builder wrote"
    dev("build", "app-dev")
    (stage("app-dev") / "stray.txt").write("left behind")

    When
    dev("build", "app-dev")

    Then "the second run saw nothing in the stage, and the stage is the second build alone"
    builder_runs.last.include?("stage_entries=0")
    children(stage("app-dev")) == ["app", "bin", "share"]
  end

  test "a builder that fails fails the verb with the script's exit status named, and leaves no artifact behind" do
    Given "a builder told to fail the app target"
    ENV["LIFECYCLE_SEAM_FAIL"] = "app"

    When
    status, stderr = refusal("package", "app-release")

    Then "the verb exited through the boundary naming the script and its status; the store holds no archive, no stamp"
    status == 1
    stderr == "dev: build script `sh ./bin/build.sh` for app-release exited 7\n"
    !(artifact_dir("app-release") / "app-release.zip").exist?
    !(artifact_dir("app-release") / "build-id.json").exist?
  end

  # --- stage → launcher ---------------------------------------------------

  test "run builds first: the builder is handed the build's axes and an empty stage, then the launcher the same axes and the stage it filled, from the repo root under the project's activation, with the words after `--` whole: #{words.inspect}" do
    When
    dev("run", "app-dev", *words)

    Then "one builder run then one launcher run, the stage the builder filled, each word one word; the verb reports the run alone"
    builder_runs == ["build target=app platform=unset config=dev cwd=#{@project} stage_entries=0 outer=unset"]
    launcher_runs == ["run target=app platform=unset config=dev stage=#{stage("app-dev")} cwd=#{@project} outer=unset args=#{args}"]
    @out.string.include?("ran app-dev (sh ./bin/run.sh)\n")
    !@out.string.include?("built app-dev")

    Where
    words                                      | args
    []                                         | ""
    ["--", "-NullRHI"]                         | "[-NullRHI]"
    ["--", "--fast", "two words", "a,b", ""]   | "[--fast][two words][a,b][]"
  end

  test "run --no-build: the launcher runs over the stage as it is, and the builder never runs" do
    Given "a built app, and a stray file in its stage"
    dev("build", "app-dev")
    (stage("app-dev") / "stray.txt").write("kept")

    When
    dev("run", "app-dev", "--no-build")

    Then
    builder_runs.size == 1
    launcher_runs.size == 1
    (stage("app-dev") / "stray.txt").read == "kept"
  end

  test "run --no-build over a target with no stage is refused naming the flag and the build to make, and the launcher never runs" do
    When
    status, stderr = refusal("run", "app-release", "--no-build")

    Then
    status == 1
    stderr == "dev: `app-release` has no stage at #{stage("app-release")}: `--no-build` given and nothing built it — " \
      "`dev run app-release` without the flag builds first, or `dev build app-release`\n"
    builder_runs.empty?
    launcher_runs.empty?
  end

  test "a builder that fails ends the run before the launcher, with the builder's status" do
    Given "a builder told to fail the app target"
    ENV["LIFECYCLE_SEAM_FAIL"] = "app"

    When
    status, stderr = refusal("run", "app-dev")

    Then
    status == 1
    stderr == "dev: build script `sh ./bin/build.sh` for app-dev exited 7\n"
    launcher_runs.empty?
  end

  test "a target without run: is refused by name" do
    When
    status, stderr = refusal("run", "tool")

    Then
    status == 1
    stderr == "dev: target 'tool' declares no `run:` — nothing executes it; declare `run: <command>` under the target to run one\n"
  end

  test "the launched process's status is the verb's: a run that exits 9 exits dev 9, the script and the status named" do
    Given "a built app whose launcher is told to fail, run over that stage"
    dev("build", "app-dev")
    ENV["LIFECYCLE_SEAM_FAIL"] = "app"

    When
    status, stderr = refusal("run", "app-dev", "--no-build")

    Then
    status == 9
    stderr == "dev: run script `sh ./bin/run.sh` for app-dev exited 9\n"
  end

  # --- stage → packager → archive -----------------------------------------

  test "archive (zip): the archive is exactly the stage — directories, modes and symlinks kept — and build-id.json records the tree, the builder and the archive's digest" do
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

  test "archive (tar, split): the stage is cut into parts of the declared size with a MANIFEST of their digests, and the parts concatenate back into the stage" do
    When
    dev("package", "big-macos")

    Then "a MANIFEST and parts of at most 1KiB, each hashing to what the MANIFEST records, the MANIFEST the archive the stamp names"
    dir = artifact_dir("big-macos")
    manifest = dir / "big-macos.MANIFEST"
    parts = manifest.each_line.map { |line| line.split(/\s+/, 2).map(&:strip) }
    parts.map(&:last) == children(dir).grep(/\.tar\.zst\.\d\d\z/)
    parts.size >= 4
    parts.all? { |sha256, name| Digest::SHA256.file(dir / name).hexdigest == sha256 }
    parts.all? { |_sha256, name| (dir / name).size <= 1024 }
    JSON.parse((dir / "build-id.json").read).fetch("archive") == "big-macos.MANIFEST"

    # The parts, joined and unpacked, are the stage's one file, byte for byte
    reassembled = reassemble(dir, parts.map(&:last))
    tree(reassembled) == ["blob.bin"]
    (reassembled / "blob.bin").binread == (stage("big-macos") / "blob.bin").binread
  end

  test "as-is: the stage's one file is adopted as the archive, its compound extension kept" do
    When
    dev("package", "bundle")

    Then
    archive = artifact_dir("bundle") / "bundle.tar.gz"
    archive.file?
    archive.binread == (stage("bundle") / "bundle-1.0.tar.gz").binread
    JSON.parse((artifact_dir("bundle") / "build-id.json").read).fetch("archive") == "bundle.tar.gz"
  end

  test "as-is: a stage holding two files is refused naming both — the stage must be one archive" do
    Given "a built stage with a second file beside the bundle"
    dev("build", "bundle")
    (stage("bundle") / "notes.txt").write("two")

    When "packaging what is there, without rebuilding"
    status, stderr = refusal("package", "bundle", "--no-build")

    Then
    status == 1
    stderr == "dev: as-is: #{stage("bundle")} holds 2 files (bundle-1.0.tar.gz, notes.txt); the stage must be one archive\n"
  end

  test "packager script: the script runs from the repo root with DEV_STAGE and DEV_ARTIFACT (the archive path without its extension), and the extension it appends is the archive's — on every package, the previous archive replaced" do
    When "packaging twice, the tree moved between: a second package of the same name"
    dev("package", "tool")
    commit("two")
    dev("package", "tool")

    Then "both runs were handed the same contract"
    packager_runs == [
      "pack target=tool stage=#{stage("tool")} artifact=#{artifact_dir("tool") / "tool"} cwd=#{@project}",
    ] * 2

    # The archive is what the script wrote under its own extension, the stamp at the second commit
    archive = artifact_dir("tool") / "tool.tar.gz"
    children(artifact_dir("tool")) == ["build-id.json", "stage", "tool.tar.gz"]
    tar_listing(archive) == ["tool.txt"]
    JSON.parse((artifact_dir("tool") / "build-id.json").read).values_at("archive", "sha") == ["tool.tar.gz", head[0, 12]]
  end

  test "packager none: the target builds, and package refuses it as never packaged" do
    Given
    dev("build", "probe")

    When
    status, stderr = refusal("package", "probe")

    Then
    status == 1
    stderr == "dev: target 'probe' declares `packager: none` — built, never packaged; `dev build probe` builds it\n"
    (stage("probe") / "probe.txt").file?
  end

  # --- the current-artifact rule ------------------------------------------

  test "a clean tree at the artifact's commit: package skips the builder and re-archives the stage as it stands" do
    Given "an artifact packaged from this clean tree"
    dev("package", "app-release")
    archive = artifact_dir("app-release") / "app-release.zip"
    first_build_id = JSON.parse((artifact_dir("app-release") / "build-id.json").read).fetch("build_id")

    When "packaging again, nothing changed"
    @out.truncate(0)
    @out.rewind
    dev("package", "app-release")

    Then "the builder ran once in all; the verb said why; the archive is the stage as it stands, under the same build id"
    builder_runs.size == 1
    @out.string.lines.first == "build skipped: the artifact is current (1.1.0+#{head[0, 12]})\n"
    # Re-archived, not reused: the bytes are not compared (Info-ZIP writes each entry's atime into its UT extra field,
    # so two packagings a second apart differ); what holds is the content, the identity, and the stamp's digest of the archive now there
    tree(unzip(archive)) == tree(stage("app-release"))
    stamp = JSON.parse((artifact_dir("app-release") / "build-id.json").read)
    stamp.fetch("build_id") == first_build_id
    stamp.fetch("archive_sha256") == Digest::SHA256.file(archive).hexdigest
  end

  test "a dirty tree, or one moved to another commit, rebuilds: the stage emptied first, the stamp saying dirty while the tree is" do
    Given "an artifact packaged from a clean tree"
    dev("package", "app-release")
    first_sha = head

    When "the tree is dirtied and packaged, then committed and packaged"
    (@project / "README.md").write("changed\n", mode: "a")
    dev("package", "app-release")
    dirty_stamp = JSON.parse((artifact_dir("app-release") / "build-id.json").read)
    commit("two")
    dev("package", "app-release")
    clean_stamp = JSON.parse((artifact_dir("app-release") / "build-id.json").read)

    Then "three builder runs, each over an emptied stage"
    builder_runs.size == 3
    builder_runs.all? { |line| line.include?("stage_entries=0") }

    # The dirty package said so in its stamp, the moved one is clean at the new commit
    dirty_stamp.fetch("dirty") == true
    dirty_stamp.fetch("build_id").start_with?("1.1.0+#{first_sha[0, 12]}.dirty.")
    clean_stamp.values_at("dirty", "sha") == [false, head[0, 12]]
  end

  # --- archive + tag → release --------------------------------------------

  test "release: bumps VERSION in a commit, tags it, runs the unit per release target at the tag — the assets and the build's fact uploaded from the host that packaged — lays the release out under .releases/<tag>/ with versioned names and digests, and publishes release.json composed from the facts" do
    Given "the origin, and a forge with no release for the tag"
    releasable!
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
  end

  test "release: a re-run at the tag after the forge refused resumes — nothing re-cut, every unit run again, the current artifacts released onto the release found" do
    Given "a first run that cut, tagged and pushed, then met a 502 at the create"
    releasable!
    forge_has_no_release
    @gh.refuses(["release", "create"], with: "HTTP 502")
    refusal("release", "1.2.0", "--yes")
    tagged = head
    @gh.calls.clear
    forge_has_release(draft: false, times: 1 + RELEASE_BUILDS.size)
    forge_reports(immutable: true)

    When
    dev("release", "1.2.0", "--yes")

    Then "HEAD is the one cut; no builder ran again (current at the tag); the release found by the cut, no fact on it, every unit run and finding it, the assets uploaded with --clobber, nothing to publish"
    head == tagged
    git("log", "--format=%s").lines.map(&:strip) == ["Bump version to 1.2.0", "one"]
    builder_runs.size == 4
    forge_log == ["find", "assets", *RELEASE_BUILDS.map { "assets" },
                  *RELEASE_BUILDS.flat_map { |target| ["find", "assets", "upload", "upload #{target}-1.2.0.release.json"] },
                  "assets", *RELEASE_BUILDS.flat_map { ["assets", "download"] }, "upload release.json", "facts"]
    @gh.calls.select { |call| call.argv.first(2) == ["release", "upload"] }.all? { |call| call.argv.last == "--clobber" }
    @out.string.include?("Resuming #{TAG}\n")
  end

  test "release: a unit run again for a build already on the release is a probe — the build current, its fact read back, nothing uploaded — and the host's .releases/<tag>/ keeps the bytes the forge holds" do
    Given "a cut release"
    cut_release
    forge_has_release(draft: false)
    release_dir = @root / "data/artifacts/seams/.releases/#{TAG}"
    linked = (release_dir / "app-release-1.2.0.zip").binread

    When
    dev("release", "1.2.0", "app-release")

    Then "the release found; the fact read and found to name this build id, its asset on; no builder, no upload"
    builder_runs.size == 4
    forge_log == ["find", "assets", "download", "assets"]
    @out.string.include?("app-release-1.2.0.zip already on #{TAG}'s release (1.2.0+#{head[0, 12]})\n")
    (release_dir / "app-release-1.2.0.zip").binread == linked
    @gh.assets(TAG).fetch("app-release-1.2.0.zip") == linked
  end

  test "release: the unit refuses a build the release does not declare, before anything is built" do
    When
    status, stderr = refusal("release", "1.2.0", "probe")

    Then
    status == 1
    stderr.include?("probe is not a release target (release.targets: app-release, big-macos, bundle, tool)")
    builder_runs.empty?
    @gh.calls.empty?
  end

  # --- release → deploy ---------------------------------------------------

  test "deploy from the store: the channel's script ships the store's artifact on the testing track with the archive's digest and the tree's commit, and the deployment is recorded at that commit" do
    Given "a packaged artifact and a ledger"
    dev("package", "app-release")
    archive = artifact_dir("app-release") / "app-release.zip"
    forge_records(9)

    When
    dev("deploy", "staging")

    Then "the script was handed the artifact and its provenance"
    shipments == [
      "ship channel=staging track=testing build=app-release artifact=#{archive} sha256=#{Digest::SHA256.file(archive).hexdigest} " \
        "sha=#{head[0, 12]} release=unset dirty=false",
    ]

    # Recorded as a success at the commit the artifact is from, on the testing track
    deployment, status = @gh.posted
    deployment.slice("ref", "environment", "payload") ==
      { "ref" => head[0, 12], "environment" => "staging", "payload" => { "schema" => 1, "track" => "testing", "builds" => [{ "build" => "app-release", "build_id" => "1.1.0+#{head[0, 12]}" }] } }
    status.fetch("state") == "success"
    @out.string.include?("✓ staging deployed! 1 archive (testing track), GitHub Deployment #9")
  end

  test "deploy --release from a fresh store: release.json and the selected archive are downloaded, verified against their digests, and shipped on the live track; the record names the tag" do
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

  test "deploy --release: an asset that does not hash to what release.json records is removed and the deploy refused before anything ships" do
    Given "a release whose archive the forge now serves altered"
    cut_release
    fresh_store!
    @gh.serves(TAG, @gh.assets(TAG).merge("app-release-1.2.0.zip" => "altered after the cut"))
    forge_has_release

    When
    status, stderr = refusal("deploy", "staging", "--release", "1.2.0")

    Then
    status == 1
    stderr.start_with?("dev: app-release-1.2.0.zip hashes to #{Digest::SHA256.hexdigest("altered after the cut")}, not the ")
    stderr.include?("release.json records — the download is removed")
    children(@root / "data2/artifacts/seams/.releases/#{TAG}") == ["release.json"]
    shipments.empty?
    @gh.posted.empty?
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

  test "deploy gh --release: a release the forge reports mutable is refused, naming the setting" do
    Given "a cut release the forge reports mutable"
    cut_release
    forge_has_release
    forge_reports(immutable: false)
    @gh.answers(["api", "--paginate", "repos/{owner}/{repo}/git/matching-refs/tags/v", "--jq", ".[]"], with: "")
    @gh.refuses(["release", "view", "--json", "tagName"], with: "release not found")
    forge_records(12)

    When
    status, stderr = refusal("deploy", "gh", "--release", "1.2.0")

    Then
    (1.._) * Dev::Lifecycle::Gh.new(root: @project) >> @gh
    status == 1
    stderr.start_with?("dev: deploy gh refuses #{TAG}: #{TAG}'s release is mutable (immutable: false)")
    @gh.posted.none? { |body| body.key?("sha") }
  end

  test "deploy gh from the store is refused: a head points at a release, never at a working artifact" do
    Given "a packaged artifact, no release"
    dev("package", "app-release")
    forge_records(13)

    When
    status, stderr = refusal("deploy", "gh")

    Then
    (1.._) * Dev::Lifecycle::Gh.new(root: @project) >> @gh
    status == 1
    stderr.start_with?("dev: deploy gh received app-release (1.1.0+#{head[0, 12]}) from the store (the testing track): a head points at a release, never at a working artifact")
  end

  # --- composition --------------------------------------------------------

  test "a project command's script calling `dev build` places the build where the outer verb would, through one dispatch, under the outer command's environment and activation" do
    Given "the real entrypoint on PATH, the test harness's guards lifted for the child (a real dev run reads its host)"
    env = {
      "PATH" => "#{File.join(DEV_ROOT, "bin")}:#{File.dirname(RbConfig.ruby)}:#{ENV.fetch("PATH")}",
      "DEV_DATA_ROOT" => (@root / "data").to_s,
      "LIFECYCLE_SEAM_LOG" => @log.to_s,
      Dev::HostProbeGuard::ENV_VAR => nil,
      Dev::ProvisioningGuard::ENV_VAR => nil,
      # The inner `shadowenv exec --dir <project>` would otherwise undo this
      # process's activation of dev's own checkout, where the gems are.
      "__shadowenv_data" => nil,
      "CI" => nil,
      "CLICOLOR_FORCE" => nil,
    }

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
    env = {
      "PATH" => "#{File.join(DEV_ROOT, "bin")}:#{File.dirname(RbConfig.ruby)}:#{ENV.fetch("PATH")}",
      "DEV_DATA_ROOT" => (@root / "data").to_s,
      "LIFECYCLE_SEAM_LOG" => @log.to_s,
      Dev::HostProbeGuard::ENV_VAR => nil,
      Dev::ProvisioningGuard::ENV_VAR => nil,
      "__shadowenv_data" => nil,
      "CI" => nil,
      "CLICOLOR_FORCE" => nil,
    }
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

  # --- two writers --------------------------------------------------------

  test "what dev writes to the store is the group's too: the stage's directories setgid and group-writable, its files, the archive, the stamp and the release directory group-writable" do
    Given
    cut_release

    When
    stage_directories = Pathname.glob(stage("app-release") / "**/").select { |path| path.lstat.directory? } << stage("app-release")
    stage_files = Pathname.glob(stage("app-release") / "**/*").select { |path| path.lstat.file? }
    release_dir = @root / "data/artifacts/seams/.releases/#{TAG}"
    written = [artifact_dir("app-release") / "app-release.zip", artifact_dir("app-release") / "build-id.json", release_dir / "release.json"] + release_dir.children

    Then "directories carry setgid and the group's rwx, files the group's rw"
    stage_directories.all? { |dir| dir.stat.mode & 0o2070 == 0o2070 }
    stage_files.all? { |file| file.stat.mode & 0o060 == 0o060 }
    written.all? { |file| file.stat.mode & 0o060 == 0o060 }
    [release_dir, release_dir.dirname, artifact_dir("app-release")].all? { |dir| dir.stat.mode & 0o070 == 0o070 }
  end

  test "a stage this user cannot empty fails the build loudly, naming the directory, its owner and its mode — never a silent build over the leftovers" do
    Given "a built stage with a directory closed to writes"
    dev("build", "app-dev")
    (stage("app-dev") / "bin").chmod(0o555)

    When
    status, stderr = refusal("build", "app-dev")

    Then "the verb failed naming the blocking directory; the builder never ran a second time"
    status == 1
    stderr.start_with?("dev: cannot empty the stage #{stage("app-dev")}: #{stage("app-dev") / "bin"} is owned by ")
    stderr.include?("(mode 555) and not writable by ")
    builder_runs.size == 1

    Cleanup
    (stage("app-dev") / "bin").chmod(0o2775)
  end

  private

  # --- the checkout -------------------------------------------------------

  # Make the copied fixture a checkout with one commit, naming a bare
  # origin `releasable!` stands up for the one verb that commits and
  # pushes (release); build, run, package and deploy read the checkout's
  # tree and commit and need none. The checkout ignores what dev
  # materializes into it (Footprint, as `dev up` leaves every adopting
  # repo): a verb's install trusts the project's shadowenv, which writes
  # under `.shadowenv.d/`, and a tree that dirties is one `package` and
  # `release` read as unclean.
  #
  # @return [void]
  def init_checkout
    Dev::Footprint::Gitignore.new.apply(@project)
    git("init", "-q", "-b", "main")
    git("add", ".")
    git("commit", "-q", "-m", "one")
    git("remote", "add", "origin", (@root / "origin.git").to_s)
  end

  # What a release asks of the checkout: the bare origin it names,
  # holding `main` as pushed with the checkout's branch tracking it —
  # what the cut reads its sync with and pushes the bump and the tag to
  # — and an identity for the bump commit the cut makes as the operator.
  #
  # @return [void]
  def releasable!
    system("git", "init", "-q", "--bare", (@root / "origin.git").to_s, exception: true)
    git("push", "-q", "-u", "origin", "main")
    git("config", "user.name", "t")
    git("config", "user.email", "t@t")
  end

  # @param args [Array<String>]
  # @return [String] what git printed
  # @raise [RuntimeError] a git that failed
  def git(*args)
    out, status = Open3.capture2e("git", "-C", @project.to_s, "-c", "user.name=t", "-c", "user.email=t@t", *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end

  # @param message [String]
  # @return [void]
  def commit(message)
    git("add", ".")
    git("commit", "-q", "--allow-empty", "-m", message)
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

  # Run one verb that must fail at the CLI boundary. dev's own refusal is
  # written through `$stderr`, read here off a StringIO; the scripts' fd 2
  # is captured around it, so the two never mix.
  #
  # @param argv [Array<String>]
  # @return [[Integer, String]] the exit status and what dev wrote to stderr
  def refusal(*argv)
    dev_stderr = StringIO.new
    status = nil
    capture_subprocess_io do
      original = $stderr
      $stderr = dev_stderr
      begin
        runner.run(argv)
        flunk "dev #{argv.join(" ")} succeeded; a refusal was expected"
      rescue SystemExit => e
        status = e.status
      ensure
        $stderr = original
      end
    end
    [status, dev_stderr.string]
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
    releasable!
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

  def packager_runs
    seam_log.grep(/\Apack /)
  end

  def shipments
    seam_log.grep(/\Aship /)
  end

  # --- the archives, read back by the real tools --------------------------

  # @param archive [Pathname] a zip
  # @return [Pathname] a directory holding its contents
  def unzip(archive)
    into = @root / "unzipped"
    into.mkpath
    system("unzip", "-q", archive.to_s, "-d", into.to_s, exception: true)
    into
  end

  # Join a split tar's parts and unpack them.
  #
  # @param dir [Pathname] where the parts are
  # @param names [Array<String>] the parts, in MANIFEST order
  # @return [Pathname] a directory holding the tar's contents
  def reassemble(dir, names)
    into = @root / "reassembled"
    into.mkpath
    joined = @root / "joined.tar.zst"
    joined.binwrite(names.map { |name| (dir / name).binread }.join)
    system("tar", "--zstd", "-xf", joined.to_s, "-C", into.to_s, exception: true)
    into
  end

  # @param archive [Pathname] a gzipped tar
  # @return [Array<String>] its entries, sorted, without the leading ./
  def tar_listing(archive)
    out, status = Open3.capture2("tar", "-tzf", archive.to_s)
    raise "tar -t failed on #{archive}" unless status.success?

    out.lines(chomp: true).map { |entry| entry.delete_prefix("./") }.reject { |entry| entry.empty? }.sort
  end
end

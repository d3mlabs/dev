# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/lifecycle_fixtures"
require "support/recording_ui"
require "fileutils"
require "pathname"
require "tmpdir"

# StoreGc over a real store in a tmpdir: which artifact directories and
# release downloads it reclaims, which it keeps, and what it says.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::StoreGcTest < Minitest::Test
  include LifecycleFixtures

  NOON = Time.utc(2026, 11, 28, 12, 0, 0)
  HEAD = "3f2a1c9d8e7b"
  AT_HEAD = Dev::Lifecycle::GitState.new(sha: HEAD, dirty: false)

  def setup
    @root = Pathname(Dir.mktmpdir("store-gc-"))
    @store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: @root.to_s)
    @ui = RecordingUi.new
    @gc = Dev::Lifecycle::StoreGc.new(store: @store, ui: @ui)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # A packaged build in the store: stage, archive and manifest, as `package` leaves them.
  def packaged(build_name, state: AT_HEAD)
    target = target(build_name)
    (@store.stage_dir(target) / "bin").mkpath
    manifest = Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.9.15", now: NOON),
      target:, state:, packaged_at: NOON, builder: "script", builder_version: nil,
      build_id: Dev::Lifecycle::BuildId.derive(state:, semver: "1.2.0", now: NOON),
      archive: "#{build_name}.zip", archive_sha256: "ab" * 32,
    )
    artifact = @store.stamp(manifest)
    artifact.archive.write("zip bytes")
    artifact
  end

  DAY = 24 * 60 * 60

  # A release's directory per version, written the given number of days
  # ago: `downloaded_releases("1.0.0" => 30, "1.1.0" => 0)`.
  def downloaded_releases(written_days_ago)
    written_days_ago.map do |version, days|
      dir = @store.release_dir(Dev::Lifecycle::ReleaseTag.new(version))
      dir.mkpath
      (dir / "release.json").write("{}")
      stamp = Time.now - (days * DAY)
      File.utime(stamp, stamp, dir)
      dir
    end
  end

  test "an artifact packaged from a clean tree at HEAD is kept whole — stage and archive — and a store with nothing stale says nothing" do
    Given
    current = packaged("cellbound-3d-win64-release")

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    @store.stage_dir(current.target).directory?
    current.archive.file?
    @store.artifact(current.target) == current
    @ui.rows == []
  end

  test "an artifact that is no longer current is reclaimed whole: packaged #{what}" do
    Given "an artifact of another commit, or of a dirty tree, beside a current one"
    stale = packaged("cellbound-3d-win64-release", state: Dev::Lifecycle::GitState.new(sha: packaged_sha, dirty: packaged_dirty))
    current = packaged("cellbound-3d-server-linux64-release")

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then "the stale directory is gone, the current one untouched, one spin under the artifacts frame"
    !stale.dir.exist?
    @store.artifact(current.target) == current
    @ui.rows == [
      [:frame, "Artifacts under #{@store.root}: 1 stale", 0],
      [:spin, "Removing #{stale.dir} (#{stale.manifest.build_id}; HEAD is #{HEAD})", 1],
    ]

    Where
    what                              | packaged_sha     | packaged_dirty
    "at an earlier commit"            | "aaaaaaaaaaaa"   | false
    "from a dirty tree at HEAD"       | HEAD             | true
    "outside a checkout"              | nil              | true
  end

  test "the tree's own uncommitted changes are not the artifact's staleness: a clean artifact at HEAD survives a gc from a dirty tree" do
    Given
    current = packaged("cellbound-3d-win64-release")

    When
    @gc.gc(state: Dev::Lifecycle::GitState.new(sha: HEAD, dirty: true), ttl: Dev::CacheTtl::DEFAULT)

    Then
    @store.artifact(current.target) == current
    @ui.rows == []
  end

  test "outside a checkout nothing is known to be stale, and every artifact is kept" do
    Given
    elsewhere = packaged("cellbound-3d-win64-release", state: Dev::Lifecycle::GitState.new(sha: "aaaaaaaaaaaa", dirty: false))

    When
    @gc.gc(state: Dev::Lifecycle::GitState.new(sha: nil, dirty: true), ttl: Dev::CacheTtl::DEFAULT)

    Then
    @store.artifact(elsewhere.target) == elsewhere
    @ui.rows == []
  end

  test "a stage without a manifest is kept: `package --no-build` trusts it, and no stamp says it is stale" do
    Given
    stage = @store.stage_dir(target("cellbound-3d-win64-dev"))
    (stage / "bin").mkpath

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    stage.directory?
    @ui.rows == []
  end

  test "a directory named for no declared build is an orphan and is reclaimed" do
    Given "a renamed target's directory, stamped, beside a current artifact"
    current = packaged("cellbound-3d-win64-release")
    orphan = @store.root / "opencell-win64-release"
    (orphan / "stage").mkpath
    (orphan / "build-id.json").write("{}")

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    !orphan.exist?
    @store.artifact(current.target) == current
    @ui.rows == [
      [:frame, "Artifacts under #{@store.root}: 1 stale", 0],
      [:spin, "Removing #{orphan} (no target declares opencell-win64-release)", 1],
    ]
  end

  test "a channel's scratch is a publisher's and is left alone" do
    Given
    scratch = @store.root / ".steam"
    (scratch / "unpacked").mkpath

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    scratch.directory?
    @ui.rows == []
  end

  test "release downloads written within the TTL are kept; the rest are reclaimed, oldest first" do
    Given "four releases: written a month ago, ten days ago, yesterday, today"
    oldest, older, newer, newest = downloaded_releases("1.0.0" => 30, "1.1.0" => 10, "1.2.0" => 1, "1.3.0" => 0)

    When "collecting at the default TTL, twice"
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)
    rows_after_first = @ui.rows.dup
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    @store.release_dirs == [newer, newest]
    rows_after_first == [
      [:frame, "Releases under #{@store.releases_dir}: 2 stale", 0],
      [:spin, "Removing #{oldest}", 1],
      [:spin, "Removing #{older}", 1],
    ]
    @ui.rows == rows_after_first # the second pass, with nothing stale, says nothing
  end

  test "a zero TTL reclaims every release download; a TTL longer than any download's age reclaims none" do
    Given
    downloaded_releases("1.0.0" => 30, "1.1.0" => 1)

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl.parse("60d"))
    kept = @store.release_dirs.size
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::ZERO)

    Then
    kept == 2
    @store.release_dirs == []
  end

  test "a corrupt manifest is the store's error, and gc does not paper over it" do
    Given
    dir = @store.dir(target("rspock"))
    dir.mkpath
    (dir / "build-id.json").write("{not json")

    When
    @gc.gc(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    raises Dev::Lifecycle::Manifest::MalformedManifestError
    dir.directory?
  end
end

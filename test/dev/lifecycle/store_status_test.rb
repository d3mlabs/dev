# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "dev/lifecycle/store_status"
require "support/lifecycle_fixtures"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# du without du: a fixed answer per path, nothing for the rest.
class FixtureDiskUsage < Dev::DiskUsage
  def initialize(sizes)
    @sizes = sizes
  end

  def size(path)
    @sizes[path.to_s]
  end
end unless defined?(FixtureDiskUsage)

# StoreStatus over a real store in a tmpdir: what it says of each artifact
# and release download, by StoreGc's rule.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::StoreStatusTest < Minitest::Test
  include LifecycleFixtures

  DAY = 24 * 60 * 60
  NOON = Time.utc(2026, 11, 28, 12, 0, 0)
  HEAD = "3f2a1c9d8e7b"
  AT_HEAD = Dev::Lifecycle::GitState.new(sha: HEAD, dirty: false)

  def setup
    @root = Pathname(Dir.mktmpdir("store-status-"))
    @store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: @root.to_s)
    @out = StringIO.new
    @status = Dev::Lifecycle::StoreStatus.new(store: @store, out: @out)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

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

  def downloaded_release(version, written_days_ago:)
    dir = @store.release_dir(Dev::Lifecycle::ReleaseTag.new(version))
    dir.mkpath
    (dir / "release.json").write("{}")
    stamp = Time.now - (written_days_ago * DAY)
    File.utime(stamp, stamp, dir)
    dir
  end

  test "report names each artifact with gc's verdict — current, stale with why, orphan — and each release download by its age" do
    Given "a current artifact, one of another commit, an orphan, a fresh release and one past the TTL"
    current = packaged("cellbound-3d-win64-release")
    stale = packaged("cellbound-3d-server-linux64-release", state: Dev::Lifecycle::GitState.new(sha: "aaaaaaaaaaaa", dirty: false))
    orphan = @store.root / "opencell-win64-release"
    (orphan / "stage").mkpath
    downloaded_release("1.2.0", written_days_ago: 12)
    downloaded_release("1.3.0", written_days_ago: 1)

    When
    @status.report(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    @out.string == <<~REPORT
      Artifacts under #{@store.root}
        cellbound-3d-server-linux64-release  #{stale.manifest.build_id}; HEAD is #{HEAD} — next gc removes it
        cellbound-3d-win64-release           current at #{HEAD} (#{current.manifest.build_id})
        opencell-win64-release               no target declares it — next gc removes it
      Releases under #{@store.releases_dir}
        v1.2.0  written 12d ago — next gc removes it
        v1.3.0  written 1d ago
    REPORT
  end

  test "outside a checkout an artifact is kept and says so; an empty store says none twice" do
    Given
    artifact = packaged("cellbound-3d-win64-release")
    empty_out = StringIO.new
    empty = Dev::Lifecycle::StoreStatus.new(
      store: Dev::Lifecycle::Store.new(project_name: "other", targets: all_declarations, data_root: @root.to_s), out: empty_out,
    )

    When
    @status.report(state: Dev::Lifecycle::GitState.new(sha: nil, dirty: true), ttl: Dev::CacheTtl::DEFAULT)
    empty.report(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    @out.string == <<~REPORT
      Artifacts under #{@store.root}
        cellbound-3d-win64-release  #{artifact.manifest.build_id}; no checkout to measure against (kept)
      Releases under #{@store.releases_dir}
        none
    REPORT
    empty_out.string.lines.values_at(1, 3) == ["  none\n", "  none\n"]
  end

  test "with a disk usage each entry carries its size; one du cannot measure reads as ?" do
    Given "an artifact du measures, a release it cannot"
    artifact = packaged("cellbound-3d-win64-release")
    release = downloaded_release("1.3.0", written_days_ago: 1)
    sized = Dev::Lifecycle::StoreStatus.new(
      store: @store, out: @out, usage: FixtureDiskUsage.new(artifact.dir.to_s => 2 * (1024**3)),
    )

    When
    sized.report(state: AT_HEAD, ttl: Dev::CacheTtl::DEFAULT)

    Then
    @out.string == <<~REPORT
      Artifacts under #{@store.root}
        cellbound-3d-win64-release  2.0 GiB  current at #{HEAD} (#{artifact.manifest.build_id})
      Releases under #{@store.releases_dir}
        #{release.basename}  ?  written 1d ago
    REPORT
  end
end

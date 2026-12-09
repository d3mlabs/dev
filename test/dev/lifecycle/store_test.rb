# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/lifecycle_fixtures"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::StoreTest < Minitest::Test
  include LifecycleFixtures

  NOON = Time.utc(2026, 11, 4, 12, 0, 0)
  CLEAN = Dev::Lifecycle::GitState.new(sha: "3f2a1c9d8e7b", dirty: false)

  test "the store keys by project name and build under <data root>/artifacts" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)

    Expect
    store.root == Pathname(root) / "artifacts/cellbound-3d"
    store.dir(target("cellbound-3d-win64-dev")) == Pathname(root) / "artifacts/cellbound-3d/cellbound-3d-win64-dev"
    store.dir(target("rspock")) == Pathname(root) / "artifacts/cellbound-3d/rspock"
    store.artifact(target("cellbound-3d-win64-dev")).nil?
    store.artifacts == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the stage and the archive stem sit inside the build's directory, beside the manifest" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)

    Expect
    store.stage_dir(target("cellbound-3d-win64-dev")) == store.dir(target("cellbound-3d-win64-dev")) / "stage"
    store.archive_stem(target("cellbound-3d-win64-dev")) == store.dir(target("cellbound-3d-win64-dev")) / "cellbound-3d-win64-dev"
    store.archive_stem(target("rspock")) == Pathname(root) / "artifacts/cellbound-3d/rspock/rspock"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a channel's scratch is a dot-directory under the store root, so it never reads as a build (dev#422)" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    steam = Dev::Lifecycle::Channel.new(
      name: "steam", accepts: [Dev::Lifecycle::TargetPattern.parse("cellbound-3d-release", all_declarations)],
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam"),
    )

    When "the publisher has left things behind in it"
    scratch = store.scratch(steam)
    scratch.mkpath
    (scratch / "build-id.json").write("{}")

    Then
    scratch == Pathname(root) / "artifacts/cellbound-3d/.steam"
    store.artifacts == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a release's downloads live under .releases/<tag>/, a dot-directory like a scratch, so they never read as a build either (dev#425)" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)

    When "a release has been downloaded"
    dir = store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.0"))
    dir.mkpath
    (dir / "release.json").write("{}")

    Then
    dir == Pathname(root) / "artifacts/cellbound-3d/.releases/v1.2.0"
    store.artifacts == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a stage without a manifest is not an artifact: a build in progress reads as unpackaged" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    store.stage_dir(target("rspock")).mkpath

    Expect
    store.artifact(target("rspock")).nil?
    store.artifacts == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "stamp writes build-id.json into the build's directory and the artifact reads back from it" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    manifest = artifact_manifest("cellbound-3d-win64-dev")

    When
    stamped = store.stamp(manifest)
    stamped.dir.join(manifest.archive).write("zip bytes")

    Then
    stamped.dir == store.dir(target("cellbound-3d-win64-dev"))
    (stamped.dir / "build-id.json").file?
    stamped.manifest == manifest
    stamped.target == target("cellbound-3d-win64-dev")
    stamped.name == "cellbound-3d-win64-dev"
    stamped.archive == stamped.dir / "cellbound-3d-win64-dev.zip"
    stamped.archive.read == "zip bytes"
    stamped.current?(CLEAN)
    !stamped.current?(Dev::Lifecycle::GitState.new(sha: "3f2a1c9d8e7b", dirty: true))
    store.artifact(target("cellbound-3d-win64-dev")) == stamped
    store.artifacts == [stamped]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "artifacts lists every stamped declared build in target order, skipping unstamped and undeclared directories" do
    Given "two stamped builds, a packaging that never finished, and an orphan from a renamed target"
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    gem = store.stamp(artifact_manifest("rspock"))
    client = store.stamp(artifact_manifest("cellbound-3d-linux64-release"))
    (store.root / "cellbound-3d-win64-dev").mkpath
    (store.root / "cellbound-3d-win64-dev/partial.zip").write("")
    (store.root / "opencell-win64-dev").mkpath
    (store.root / "opencell-win64-dev/build-id.json").write("{}")

    Expect
    store.artifacts == [client, gem]
    store.artifact(target("cellbound-3d-win64-dev")).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a directory whose manifest is of another build is corrupt, and an error" do
    Given "a manifest of one build written under another build's directory"
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    wrong_dir = store.dir(target("cellbound-3d-win64-release"))
    wrong_dir.mkpath
    artifact_manifest("cellbound-3d-win64-dev").write(wrong_dir)

    When
    store.artifact(target("cellbound-3d-win64-release"))

    Then
    error = raises(Dev::Lifecycle::Store::MisnamedArtifactError)
    error.message.include?("named for cellbound-3d-win64-release")
    error.message.include?("says cellbound-3d-win64-dev")

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a manifest that cannot be read surfaces as the manifest's own error" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    dir = store.dir(target("rspock"))
    dir.mkpath
    (dir / "build-id.json").write("{not json")

    When
    store.artifacts

    Then
    raises Dev::Lifecycle::Manifest::MalformedManifestError

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "artifacts are values over their directory and manifest" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    manifest = artifact_manifest("rspock")

    Expect
    Dev::Lifecycle::Artifact.new(dir: store.dir(target("rspock")), manifest: manifest) ==
      Dev::Lifecycle::Artifact.new(dir: store.dir(target("rspock")), manifest: manifest)
    Dev::Lifecycle::Artifact.new(dir: store.dir(target("rspock")), manifest: manifest).hash ==
      Dev::Lifecycle::Artifact.new(dir: store.dir(target("rspock")), manifest: manifest).hash
    Dev::Lifecycle::Artifact.new(dir: store.dir(target("rspock")), manifest: manifest) !=
      Dev::Lifecycle::Artifact.new(dir: store.root / "elsewhere", manifest: manifest)

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "an artifact's files are what a step uploads and a fetch brings back: the one archive, then the manifest" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    artifact = Dev::Lifecycle::Artifact.new(dir: store.dir(target("rspock")), manifest: artifact_manifest("rspock"))

    Expect
    artifact.files == [artifact.dir / "rspock.zip", artifact.dir / "build-id.json"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a split artifact's files are the MANIFEST, the parts it lists in order, then the manifest" do
    Given "a MANIFEST naming two parts"
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    dir = store.dir(target("rspock")).tap(&:mkpath)
    (dir / "rspock.tar.zst.00").write("a")
    (dir / "rspock.tar.zst.01").write("b")
    Dev::Lifecycle::PartList.of([dir / "rspock.tar.zst.00", dir / "rspock.tar.zst.01"]).write(dir / "rspock.MANIFEST")
    manifest = artifact_manifest("rspock", archive: "rspock.MANIFEST")
    artifact = Dev::Lifecycle::Artifact.new(dir:, manifest:)

    Expect
    artifact.files == [dir / "rspock.MANIFEST", dir / "rspock.tar.zst.00", dir / "rspock.tar.zst.01", dir / "build-id.json"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "orphans are the build directories no declared target accounts for; dot-directories and files are neither builds nor orphans" do
    Given "a stamped build, an unstamped one, two directories of renamed targets, a scratch, a release and a stray file"
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    store.stamp(artifact_manifest("rspock"))
    store.stage_dir(target("cellbound-3d-win64-dev")).mkpath
    (store.root / "opencell-win64-dev").mkpath
    (store.root / "cellbound-2d-win64-dev/stage").mkpath
    (store.root / ".steam").mkpath
    store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.0")).mkpath
    (store.root / "notes.txt").write("")

    Expect
    store.orphans == [store.root / "cellbound-2d-win64-dev", store.root / "opencell-win64-dev"]
    store.artifacts.map(&:name) == ["rspock"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a store that does not exist yet has no orphans and no release downloads" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)

    Expect
    store.orphans == []
    store.release_dirs == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "release_dirs lists every release's directory under .releases/, which releases_dir names" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.0")).mkpath
    store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.10.0")).mkpath
    (store.releases_dir / "notes.txt").write("")

    Expect
    store.releases_dir == Pathname(root) / "artifacts/cellbound-3d/.releases"
    store.release_dirs == [store.releases_dir / "v1.10.0", store.releases_dir / "v1.2.0"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "remove takes one of the store's directories away whole, whichever kind it is" do
    Given "a stamped build with a stage, an orphan and a release"
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    stamped = store.stamp(artifact_manifest("rspock"))
    (store.stage_dir(target("rspock")) / "lib").mkpath
    orphan = store.root / "opencell-win64-dev"
    (orphan / "stage").mkpath
    release = store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.0"))
    release.mkpath
    (release / "release.json").write("{}")

    When
    store.remove(stamped.dir)
    store.remove(orphan)
    store.remove(release)

    Then
    !stamped.dir.exist?
    !orphan.exist?
    !release.exist?
    store.artifact(target("rspock")).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "remove refuses a directory outside the store, or the store root itself: #{what}" do
    Given
    root = Dir.mktmpdir("store-")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root)
    (Pathname(root) / "artifacts/other-project/build").mkpath

    When
    store.remove(directory.call(store, root))

    Then
    raises Dev::Lifecycle::Store::OutsideStoreError
    (Pathname(root) / "artifacts/other-project/build").directory?

    Cleanup
    FileUtils.rm_rf(root)

    Where
    what                   | directory
    "another project's"    | ->(_store, root) { Pathname(root) / "artifacts/other-project/build" }
    "the store root"       | ->(store, _root) { store.root }
    "a sibling by prefix"  | ->(_store, root) { Pathname(root) / "artifacts/cellbound-3d-too" }
  end

  private

  def artifact_manifest(build_name, archive: "#{build_name}.zip")
    Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      target: target(build_name),
      state: CLEAN,
      packaged_at: NOON,
      builder: "script",
      builder_version: nil,
      build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"),
      archive:,
      archive_sha256: "ab" * 32,
    )
  end
end

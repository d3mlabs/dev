# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/deps/brew_repository"
require "dev/deps/gh_repository"
require "dev/deps/lockfile_store"
require "dev/lifecycle"
require "digest"
require "fileutils"
require "json"
require "pathname"
require "support/lifecycle_fixtures"
require "support/release_forge_gh"
require "time"
require "tmpdir"

# One artifact onto its release from the host that packaged it, over a
# real store and a ReleaseForgeGh: the guard before the build, the gather
# into `.releases/<tag>/`, the upload, the fact — and the probe that a
# second run is.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ReleaseUploadTest < Minitest::Test
  include LifecycleFixtures

  TAG = Dev::Lifecycle::ReleaseTag.new("1.2.0")
  NOON = Time.utc(2026, 11, 6, 12, 0, 0)
  CLEAN = Dev::Lifecycle::GitState.new(sha: "0123456789ab", dirty: false)
  DIRTY = Dev::Lifecycle::GitState.new(sha: "0123456789ab", dirty: true)
  NO_GIT = Dev::Lifecycle::GitState.new(sha: nil, dirty: false)
  NotAtReleaseError = Dev::Lifecycle::ReleaseUpload::NotAtReleaseError
  NoReleaseError = Dev::Lifecycle::ReleaseUpload::NoReleaseError
  URL = "https://github.com/d3mlabs/cellbound-3d/releases/tag/v1.2.0"

  def setup
    @root = Pathname(Dir.mktmpdir("release-upload-"))
    @gh = ReleaseForgeGh.new(root: @root)
    @store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: (@root / "data").to_s)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def releases
    Dev::Lifecycle::GithubReleases.new(gh: @gh)
  end

  def facts(declarations: all_declarations)
    Dev::Lifecycle::ReleaseFacts.new(releases:, targets: declarations, store: @store, clock: -> { NOON })
  end

  # The upload over this project's lock — none, unless a test writes one
  # at @root — and the repositories its pins need read back through.
  def upload(declarations: all_declarations)
    exports = Dev::Lifecycle::ExportedPins.new(
      closure: Dev::Lifecycle::Closure.new(declarations:, lock_groups: lock_store.read.integrations_by_group, kinds: Dev::Deps::Registry.kinds),
      lock_store:, repositories: { gh: Dev::Deps::GhRepository.new, brew: Dev::Deps::BrewRepository.new }, kinds: Dev::Deps::Registry.kinds, entries: Dev::Deps::LockEntry.new,
    )
    Dev::Lifecycle::ReleaseUpload.new(releases:, facts: facts(declarations:), store: @store, exports:)
  end

  def lock_store
    Dev::Deps::LockfileStore.new(dir: @root)
  end

  # An artifact in the store: the archive written with these bytes, the
  # manifest stamped from this tree state.
  def artifact(build_name, bytes: "zip bytes", state: CLEAN, build_id: "1.2.0+0123456789ab", declarations: all_declarations)
    target = target(build_name, declarations:)
    dir = @store.dir(target)
    dir.mkpath
    archive = "#{build_name}.zip"
    # As the packager does (Archive#remove_previous): the earlier file is
    # removed, not rewritten in place, so a hard link to it keeps its bytes.
    (dir / archive).delete if (dir / archive).file?
    (dir / archive).write(bytes)
    manifest = Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(now: NOON), target:, state:, packaged_at: NOON,
      builder: "script", builder_version: nil, build_id: Dev::Lifecycle::BuildId.new(build_id),
      archive:, archive_sha256: Digest::SHA256.hexdigest(bytes),
    )
    Dev::Lifecycle::Artifact.new(dir:, manifest:)
  end

  def forge_has_release
    @gh.answers(["release", "view"], with: { "url" => URL, "isDraft" => true })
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

  def released_dir
    @store.release_dir(TAG)
  end

  test "releasable: a clean tree, a VERSION that is the tag's (or none), a release on the forge — in that order, the forge asked last" do
    Given
    forge_has_release

    When
    upload.assert_releasable!(TAG, state: CLEAN, version:)

    Then
    forge_log == ["find"]

    Where
    version | _
    "1.2.0" | nil
    nil     | nil
  end

  test "refused before the build: #{what}" do
    Given
    @gh.refuses(["release", "view"], with: "release not found")

    When
    upload.assert_releasable!(TAG, state:, version:)

    Then "the refusal names the rule; the forge was not asked when the tree alone decides"
    error = raises(error_class)
    error.message.include?(said)
    forge_log == asked

    Where
    what                                 | state      | version | error_class       | said                                                                  | asked
    "a dirty tree"                       | DIRTY      | "1.2.0" | NotAtReleaseError | "the tree is not clean: an artifact packaged from it is not v1.2.0's" | []
    "no checkout"                        | NO_GIT     | "1.2.0" | NotAtReleaseError | "the tree is not a checkout"                                          | []
    "a VERSION that is not the tag's"    | CLEAN      | "1.1.0" | NotAtReleaseError | "VERSION reads 1.1.0, not 1.2.0: the tree is not at v1.2.0"           | []
    "a tag with no release on the forge" | CLEAN      | "1.2.0" | NoReleaseError    | "v1.2.0 has no release on the forge — `dev release 1.2.0` creates it" | ["find"]
  end

  test "a first upload: the archive hard-linked into .releases/<tag>/ under its release name, uploaded with --clobber, then the build's fact recorded beside it" do
    Given
    zipped = artifact("cellbound-3d-win64-release")

    When
    uploaded = upload.upload(zipped, tag: TAG)

    Then "the entry is the store's digest and build id; the fact says the same; the release dir is the link and the fact"
    !uploaded.already
    uploaded.entry.to_json_hash == {
      "build" => "cellbound-3d-win64-release", "name" => "cellbound-3d-win64-release-1.2.0.zip",
      "sha256" => Digest::SHA256.hexdigest("zip bytes"), "build_id" => "1.2.0+0123456789ab", "exports" => [],
    }
    forge_log == ["assets", "upload cellbound-3d-win64-release-1.2.0.zip", "upload cellbound-3d-win64-release-1.2.0.release.json"]
    @gh.calls[1].argv.last == "--clobber"
    @gh.attached("v1.2.0").fetch("cellbound-3d-win64-release-1.2.0.zip") == "zip bytes"
    JSON.parse(@gh.attached("v1.2.0").fetch("cellbound-3d-win64-release-1.2.0.release.json")).fetch("archive") == uploaded.entry.to_json_hash
    released_dir.children.map { |file| file.basename.to_s }.sort ==
      ["cellbound-3d-win64-release-1.2.0.release.json", "cellbound-3d-win64-release-1.2.0.zip"]
    (released_dir / "cellbound-3d-win64-release-1.2.0.zip").stat.ino == zipped.archive.stat.ino
  end

  test "the entry carries what the build exports to a consumer of the release: the lock's pins in the groups its target exports, read after the build" do
    Given "a lock pinning ai-flow in the root group, which every artifact exports by default"
    (@root / "deps.lock").write(<<~YAML)
      gh:
        ai-flow:
          group: project
          version: v1.1.2
          source: 0b19a372029d4df04fe663b61bc436fc0178c43a
          repo: d3mlabs/ai-flow
    YAML

    When
    uploaded = upload.upload(artifact("cellbound-3d-win64-release"), tag: TAG)

    Then "the entry and the fact on the forge say the same: the pin at its address, carried with its source and facts"
    uploaded.entry.to_json_hash.fetch("exports") == [
      { "integration" => "gh", "name" => "ai-flow", "coordinate" => { "repo" => "d3mlabs/ai-flow" }, "version" => "v1.1.2", "targets" => [],
        "source" => "0b19a372029d4df04fe663b61bc436fc0178c43a", "metadata" => { "repo" => "d3mlabs/ai-flow" } },
    ]
    JSON.parse(@gh.attached("v1.2.0").fetch("cellbound-3d-win64-release-1.2.0.release.json")).dig("archive", "exports") ==
      uploaded.entry.to_json_hash.fetch("exports")
  end

  test "the entry carries, apart from its exports, the tooling of the integrations its build carries: the pins of the groups each carried target exports, whole" do
    Given "a lock pinning xcodes in the xcode group, held on darwin; dev-core carries the xcode integration"
    (@root / "deps.lock").write(XCODES_LOCK)

    When
    uploaded = upload(declarations: carrying_declarations).upload(artifact("dev-core", declarations: carrying_declarations), tag: TAG)

    Then "the entry and the fact on the forge say the same: the pin whole, placement kept, under its group; nothing of it among the exports"
    uploaded.entry.exports == []
    uploaded.entry.carries == XCODES_CARRIED
    uploaded.entry.to_json_hash.fetch("carries") == {
      "xcode" => [
        { "integration" => "brew", "name" => "xcodes", "coordinate" => { "tap" => "xcodesorg/made" }, "version" => "1.6.2", "targets" => [],
          "source" => "xcodesorg/made@def456", "metadata" => { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] } } },
      ],
    }
    JSON.parse(@gh.attached("v1.2.0").fetch("dev-core-1.2.0.release.json")).dig("archive", "carries") ==
      uploaded.entry.to_json_hash.fetch("carries")
  end

  test "the entry records what the build installs at a destination: the pins of its closure, whole — here the integration target's own group" do
    Given
    (@root / "deps.lock").write(XCODES_LOCK)

    When
    uploaded = upload(declarations: carrying_declarations).upload(artifact("xcode-integration", declarations: carrying_declarations), tag: TAG)

    Then
    uploaded.entry.deps == XCODES_CARRIED.by_group.fetch(:xcode)
    uploaded.entry.carries.empty?
    JSON.parse(@gh.attached("v1.2.0").fetch("xcode-integration-1.2.0.release.json")).dig("archive", "deps").map { |export| export["name"] } == ["xcodes"]
  end

  test "a second run for the same build id is a probe: the fact read back names it and its asset is on, so nothing is gathered or uploaded — even when `package` re-archived the slot to other bytes" do
    Given "the build on the release, then its slot re-archived (zip stores the atime it read at; the tree is the same)"
    first = upload.upload(artifact("cellbound-3d-win64-release", bytes: "zip bytes"), tag: TAG)
    rearchived = artifact("cellbound-3d-win64-release", bytes: "same tree, other zip bytes")
    @gh.calls.clear

    When
    again = upload.upload(rearchived, tag: TAG)

    Then "already on; the entry is the forge's (the bytes release.json will record), the link here still those bytes"
    again.already
    again.entry.to_json_hash == first.entry.to_json_hash
    forge_log == ["assets", "download", "assets"]
    @gh.attached("v1.2.0").fetch("cellbound-3d-win64-release-1.2.0.zip") == "zip bytes"
    (released_dir / "cellbound-3d-win64-release-1.2.0.zip").read == "zip bytes"
    rearchived.archive.read == "same tree, other zip bytes"
  end

  test "a fact from another build id — the build released before from another commit — is superseded: this artifact is uploaded over it and the fact rewritten" do
    Given
    upload.upload(artifact("cellbound-3d-win64-release", bytes: "old", build_id: "1.2.0+abcdef012345"), tag: TAG)
    @gh.calls.clear

    When
    uploaded = upload.upload(artifact("cellbound-3d-win64-release", bytes: "new"), tag: TAG)

    Then
    !uploaded.already
    forge_log == ["assets", "download", "upload cellbound-3d-win64-release-1.2.0.zip", "upload cellbound-3d-win64-release-1.2.0.release.json"]
    @gh.attached("v1.2.0").fetch("cellbound-3d-win64-release-1.2.0.zip") == "new"
    JSON.parse(@gh.attached("v1.2.0").fetch("cellbound-3d-win64-release-1.2.0.release.json")).dig("archive", "build_id") == "1.2.0+0123456789ab"
  end

  test "a fact whose asset is gone from the release — removed by hand — does not count: the artifact is uploaded again" do
    Given
    upload.upload(artifact("cellbound-3d-win64-release"), tag: TAG)
    @gh.attached("v1.2.0").delete("cellbound-3d-win64-release-1.2.0.zip")
    @gh.calls.clear

    When
    uploaded = upload.upload(artifact("cellbound-3d-win64-release"), tag: TAG)

    Then
    !uploaded.already
    forge_log.first(3) == ["assets", "download", "assets"]
    @gh.attached("v1.2.0").key?("cellbound-3d-win64-release-1.2.0.zip")
  end

  test "an artifact stamped from a dirty tree is refused before anything reaches the forge: a release carries what was packaged from a clean tree at its tag" do
    Given
    dirty = artifact("cellbound-3d-win64-release", state: DIRTY, build_id: "1.2.0+0123456789ab.dirty.20261106T120000Z")

    When
    upload.upload(dirty, tag: TAG)

    Then
    raises(Dev::Lifecycle::ReleaseUpload::NotAtReleaseError)
    @gh.calls.empty?
    !released_dir.exist?
  end

  test "a release published and frozen refuses the upload with the forge's fact: nothing recorded" do
    Given
    @gh.refuses(["release", "upload"], with: "HTTP 422: Cannot upload assets to an immutable release.")

    When
    upload.upload(artifact("cellbound-3d-win64-release"), tag: TAG)

    Then
    raises(Dev::Lifecycle::GithubReleases::FrozenError)
    @gh.attached("v1.2.0").empty?
  end
end

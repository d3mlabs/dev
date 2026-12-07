# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "json"
require "pathname"
require "support/lifecycle_fixtures"
require "support/release_forge_gh"
require "time"
require "tmpdir"

# The per-build facts a release's units leave on the forge and its cut
# composes from, over a real store and a ReleaseForgeGh that keeps what is
# uploaded: each fact its own asset, written in this host's
# `.releases/<tag>/` first.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ReleaseFactsTest < Minitest::Test
  include LifecycleFixtures

  TAG = Dev::Lifecycle::ReleaseTag.new("1.2.0")
  NOON = Time.utc(2026, 11, 6, 12, 0, 0)
  SHA = "0123456789abcdef0123456789abcdef01234567"

  def setup
    @root = Pathname(Dir.mktmpdir("release-facts-"))
    @gh = ReleaseForgeGh.new(root: @root)
    @store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: (@root / "data").to_s)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def facts
    Dev::Lifecycle::ReleaseFacts.new(releases: Dev::Lifecycle::GithubReleases.new(gh: @gh), targets: all_declarations, store: @store, clock: -> { NOON })
  end

  def entry(build_name, build_id: "1.2.0+0123456789ab")
    Dev::Lifecycle::Manifest::Release::Archive.new(
      target: target(build_name), name: "#{build_name}-1.2.0.zip", sha256: "f" * 64, build_id: Dev::Lifecycle::BuildId.new(build_id),
    )
  end

  def forge_log
    @gh.calls.map { |call| call.argv.first(2).join(" ") }
  end

  test "a build no unit has recorded has no fact: the release's assets are listed, nothing downloaded" do
    Expect
    facts.read(TAG, target("cellbound-3d-win64-release")).nil?
    forge_log == ["release view"]
  end

  test "record writes the build's fact in this host's .releases/<tag>/ and uploads it under its own name; read brings it back" do
    When
    recorded = facts.record(TAG, entry("cellbound-3d-win64-release"))
    read = facts.read(TAG, target("cellbound-3d-win64-release"))

    Then "one asset per build, named for it; the file here is the file there"
    name = "cellbound-3d-win64-release-1.2.0.release.json"
    @gh.attached("v1.2.0").keys == [name]
    (@store.release_dir(TAG) / name).read == @gh.attached("v1.2.0").fetch(name)
    JSON.parse(@gh.attached("v1.2.0").fetch(name)) == {
      "stamp" => recorded.stamp.to_json_hash, "tag" => "v1.2.0",
      "archive" => { "build" => "cellbound-3d-win64-release", "name" => "cellbound-3d-win64-release-1.2.0.zip", "sha256" => "f" * 64, "build_id" => "1.2.0+0123456789ab", "exports" => [] },
    }
    read == recorded
    forge_log == ["release upload", "release view", "release download"]
  end

  test "two builds' facts are two files: recording one never rewrites the other's" do
    When
    facts.record(TAG, entry("cellbound-3d-win64-release"))
    facts.record(TAG, entry("cellbound-3d-server-linux64-release", build_id: "1.2.0+0123456789ab"))
    facts.record(TAG, entry("cellbound-3d-win64-release", build_id: "1.2.0+abcdef012345"))

    Then
    @gh.attached("v1.2.0").keys.sort == ["cellbound-3d-server-linux64-release-1.2.0.release.json", "cellbound-3d-win64-release-1.2.0.release.json"]
    facts.read(TAG, target("cellbound-3d-win64-release")).archive.build_id == Dev::Lifecycle::BuildId.new("1.2.0+abcdef012345")
    facts.read(TAG, target("cellbound-3d-server-linux64-release")).archive.build_id == Dev::Lifecycle::BuildId.new("1.2.0+0123456789ab")
  end

  test "release composes release.json from the entries in the order given, writes it here and uploads it" do
    When
    manifest = facts.release(TAG, sha: SHA, archives: [entry("cellbound-3d-win64-release"), entry("rspock")])

    Then
    manifest.tag == "v1.2.0"
    manifest.sha == SHA
    manifest.archives.map(&:name) == ["cellbound-3d-win64-release-1.2.0.zip", "rspock-1.2.0.zip"]
    Dev::Lifecycle::Manifest::Release.read(@store.release_dir(TAG), targets: all_declarations) == manifest
    JSON.parse(@gh.attached("v1.2.0").fetch("release.json")) == manifest.to_json_hash
    forge_log == ["release upload"]
  end

  test "a tag with no release on the forge is the forge's refusal on read" do
    Given
    @gh.refuses(["release", "view", "v1.2.0", "--json", "assets"], with: "release not found")

    When
    facts.read(TAG, target("rspock"))

    Then
    raises(Dev::Lifecycle::GithubReleases::AssetMissingError)
  end
end

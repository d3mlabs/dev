# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/admission"
require "dev/deps/package_id"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "fileutils"
require "tmpdir"
require "yaml"

# LockfileStore over a real temp directory: what deps.lock looks like, and
# what reads back from it.
transform!(RSpock::AST::Transformation)
class Dev::Deps::LockfileStoreTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("dev-lockfile-service-test-")
    @service = Dev::Deps::LockfileStore.new(dir: @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  def dep(name, integration, group: :project, env: nil, version: "1.0", hash: nil, source: nil, metadata: {}, admissions: [])
    placement = Dev::Deps::Placement.new(group:, env:)
    Dev::Deps::Dependency.new(name:, integration:, placement:, version:, hash:, source:, metadata:, admissions:)
  end

  def lock_text
    File.read(File.join(@dir, "deps.lock"))
  end

  test "write and read round-trip a lock through YAML, as the same lock" do
    Given "a lock with two dependencies"
    lockfile = Dev::Deps::Lockfile.new([
      dep("boost", :cmake, version: "1.90.0", hash: "SHA256=deadbeef", metadata: { "url" => "https://example.com/boost.tar.gz" }),
      dep("luaunit", :luarocks, group: :test, version: "3.5-1", hash: "SHA256=abc123"),
    ])

    When "writing and reading back"
    @service.write(lockfile)
    read = @service.read

    Then
    read == lockfile
    read.pins[0].metadata == { "url" => "https://example.com/boost.tar.gz" }
    read.pins[1].group == :test
  end

  test "every attribute a pin carries survives the round-trip: its admissions, install instructions, an image's container shape, a source" do
    Given "pins as the DSL and resolver mint them"
    image_metadata = {
      "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
      "apt" => ["winbind"], "registry" => "ghcr.io/d3mlabs", "persist" => true,
      "volumes" => ["~/.dev/engines/unreal-engine-css:/ue"], "run_env" => { "STAGING_DEPLOY_KEY" => "staging/deploy_key" },
    }
    wwise_metadata = { "integration_version" => "2023.1.14.3555", "ue" => "5.6", "packages" => ["SDK"], "deployment_platforms" => ["Linux", ""] }
    lockfile = Dev::Deps::Lockfile.new([
      dep("xcodes", :brew, group: :editor, version: "1.6.2", metadata: { "host" => "darwin" }, admissions: [Dev::Deps::Admission::ByNeed.new(integration: :xcode)]),
      dep("cursor-cli", :cask, group: :dev, version: nil, metadata: { "cask" => true },
        admissions: [Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow"))]),
      dep("Wwise", :wwise, group: :build, version: "2023.1.14.8770", metadata: wwise_metadata),
      dep("snappy-linux", :image, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}", metadata: image_metadata),
      dep("zlib", :brew, version: "1.3", source: "homebrew/core@0f1ba9ea", metadata: { "tap_commit" => "0f1ba9ea" }),
      dep("kimimaro", :pip, version: "5.9.0", hash: "SHA256=k", source: "kimimaro==5.9.0"),
    ])

    When "writing and reading back"
    @service.write(lockfile)
    read = @service.read

    Then "the lock reads back equal, the root group is written as project, and a source is its own key beside the hash; admissions are the lock's needed_by and admitted_by lines, after the metadata, and never metadata"
    read == lockfile
    read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "xcodes")).admissions == [Dev::Deps::Admission::ByNeed.new(integration: :xcode)]
    read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "xcodes")).metadata == { "host" => "darwin" }
    YAML.safe_load(lock_text).fetch("brew").fetch("xcodes").keys == %w[group version host needed_by]
    YAML.safe_load(lock_text).fetch("cask").fetch("cursor-cli") == { "group" => "dev", "cask" => true, "admitted_by" => ["gh:ai-flow"] }
    read.pin(Dev::Deps::PackageId.new(integration: :image, name: "snappy-linux")).metadata == image_metadata
    YAML.safe_load(lock_text).fetch("pip").fetch("kimimaro") ==
      { "group" => "project", "version" => "5.9.0", "hash" => "SHA256=k", "source" => "kimimaro==5.9.0" }
  end

  test "read takes every group as written: `app` is an ordinary group, not the root under another name" do
    Given "a lock with a pin in `app` beside one in `build`"
    File.write(File.join(@dir, "deps.lock"), <<~YAML)
      brew:
        zlib: { group: app, version: "1.3", source: homebrew/core@0f1ba9ea }
        cmake: { group: build, version: "4.4.4", source: homebrew/core@0f1ba9ea }
    YAML

    When "reading"
    lockfile = @service.read

    Then "each pin's group is the one the file names"
    lockfile.pin(Dev::Deps::PackageId.new(integration: :brew, name: "zlib")).group == :app
    lockfile.pin(Dev::Deps::PackageId.new(integration: :brew, name: "cmake")).group == :build
    lockfile == Dev::Deps::Lockfile.new([
      dep("zlib", :brew, group: :app, version: "1.3", source: "homebrew/core@0f1ba9ea"),
      dep("cmake", :brew, group: :build, version: "4.4.4", source: "homebrew/core@0f1ba9ea"),
    ])
  end

  test "the file is one deps.lock, sections by integration, pins keyed by name, scope attributes beside the version" do
    Given "pins across groups, two under one name, one env-scoped"
    @service.write(Dev::Deps::Lockfile.new([
      dep("zlib", :cmake, version: "1.3.1"),
      dep("zlib", :brew, version: "1.3"),
      dep("cmake", :brew, group: :build, version: "3.31.4"),
      dep("powershell", :brew, group: :build, env: "ci", version: "7.4.0", metadata: { "tap" => "d3mlabs/d3mlabs" }),
    ]))
    yaml = YAML.safe_load(lock_text)

    Expect "the header names the verb; the payload is pure pins"
    lock_text.start_with?("# Generated by dev. Do not edit.\n# Edit dependencies.rb and run dev deps update to change.\n\n")
    yaml.keys == ["cmake", "brew"]
    yaml["cmake"]["zlib"]["version"] == "1.3.1"
    yaml["brew"]["zlib"]["version"] == "1.3"
    !yaml["cmake"]["zlib"].key?("integration")
    yaml["brew"]["cmake"]["group"] == "build"
    yaml["brew"]["powershell"] == { "group" => "build", "version" => "7.4.0", "tap" => "d3mlabs/d3mlabs", "env" => "ci" }
    !yaml.key?("env")
  end

  test "the file records nothing about the manifest or the resolution: no digest, no unkeepable note" do
    Given "a steam branch tip beside a sourced formula"
    @service.write(Dev::Deps::Lockfile.new([
      dep("zlib", :brew, version: "1.3", source: "homebrew/core@0f1ba9ea"),
      dep("SatisfactoryServer", :steam, version: "15400000", metadata: { "app" => "1690800", "branch" => "public" }),
      dep("gtest", :cmake, group: :test, version: "v1.17.0", source: "a" * 40, metadata: { "repo" => "https://github.com/google/googletest" }),
    ]))

    Expect
    lock_text.lines.count { |line| line.start_with?("#") } == 2
    @service.read.unkeepable.map(&:name) == ["SatisfactoryServer"]
  end

  test "a lock that pins nothing is no file: reading an empty directory is the empty lock, writing the empty lock removes the file" do
    Given "a written lock, and an empty directory"
    @service.write(Dev::Deps::Lockfile.new([dep("boost", :cmake)]))
    empty_dir = Dir.mktmpdir("empty-")

    When "writing the empty lock"
    @service.write(Dev::Deps::Lockfile::EMPTY)

    Then
    !@service.exists?
    @service.read == Dev::Deps::Lockfile::EMPTY
    Dev::Deps::LockfileStore.new(dir: empty_dir).read == Dev::Deps::Lockfile::EMPTY

    Cleanup
    FileUtils.rm_rf(empty_dir)
  end

  test "exists? is whether the directory carries a deps.lock" do
    Given "no lock yet"
    before = @service.exists?

    When "one is written"
    @service.write(Dev::Deps::Lockfile.new([dep("boost", :cmake)]))

    Then
    !before
    @service.exists?
  end

  test "read ignores the comment header older devs wrote — a manifest digest and an unkeepable note" do
    Given "a lock as a dev before this one wrote it"
    File.write(File.join(@dir, "deps.lock"), <<~LOCK)
      # Generated by dev. Do not edit.
      # Edit dependencies.rb and run dev deps update to change.
      # dependencies-digest: #{"a" * 64}
      # re-resolved on every dev deps update (no source the lock can hold): steam/SatisfactoryServer

      brew:
        zlib: { group: app, version: "1.3", source: homebrew/core@0f1ba9ea }
      steam:
        SatisfactoryServer: { group: app, version: "15400000", app: "1690800" }
    LOCK

    Expect
    @service.read.pins.map(&:name) == ["zlib", "SatisfactoryServer"]
  end
end

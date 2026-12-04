# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_id"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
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
  end

  def dep(name, integration, group: :project, version: "1.0", hash: nil, source: nil, metadata: {})
    Dev::Deps::Dependency.new(name:, integration:, group:, version:, hash:, source:, metadata:)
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

  test "every attribute a pin carries survives the round-trip: needed_by, install instructions, an image's container shape, a source" do
    Given "pins as the DSL and resolver mint them"
    image_metadata = {
      "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
      "apt" => ["winbind"], "registry" => "ghcr.io/d3mlabs", "persist" => true,
      "volumes" => ["~/.dev/engines/unreal-engine-css:/ue"], "run_env" => { "STAGING_DEPLOY_KEY" => "staging/deploy_key" },
    }
    wwise_metadata = { "integration_version" => "2023.1.14.3555", "ue" => "5.6", "packages" => ["SDK"], "deployment_platforms" => ["Linux", ""] }
    lockfile = Dev::Deps::Lockfile.new([
      dep("xcodes", :brew, group: :editor, version: "1.6.2", metadata: { "host" => "darwin", Dev::Deps::Dependency::NEEDED_BY => ["xcode"] }),
      dep("Wwise", :wwise, group: :build, version: "2023.1.14.8770", metadata: wwise_metadata),
      dep("snappy-linux", :image, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}", metadata: image_metadata),
      dep("zlib", :brew, version: "1.3", source: "homebrew/core@0f1ba9ea", metadata: { "tap_commit" => "0f1ba9ea" }),
      dep("kimimaro", :pip, version: "5.9.0", hash: "SHA256=k", source: "kimimaro==5.9.0"),
    ])

    When "writing and reading back"
    @service.write(lockfile)
    read = @service.read

    Then "the lock reads back equal, the root group is written as project, and a source is its own key beside the hash"
    read == lockfile
    read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "xcodes")).metadata[Dev::Deps::Dependency::NEEDED_BY] == ["xcode"]
    read.pin(Dev::Deps::PackageId.new(integration: :image, name: "snappy-linux")).metadata == image_metadata
    YAML.safe_load(lock_text).fetch("pip").fetch("kimimaro") ==
      { "group" => "project", "version" => "5.9.0", "hash" => "SHA256=k", "source" => "kimimaro==5.9.0" }
  end

  test "read takes the root group under its former name: a lock written before `project` says `group: app` on every root pin" do
    Given "a lock as a dev before the rename wrote it, a root pin beside a grouped one"
    File.write(File.join(@dir, "deps.lock"), <<~YAML)
      brew:
        zlib: { group: app, version: "1.3", source: homebrew/core@0f1ba9ea }
        cmake: { group: build, version: "4.4.4", source: homebrew/core@0f1ba9ea }
    YAML

    When "reading"
    lockfile = @service.read

    Then "the root pin's group is the root group; every other group is read as written"
    lockfile.pin(Dev::Deps::PackageId.new(integration: :brew, name: "zlib")).group == Dev::Deps::Scope::ROOT_GROUP
    lockfile.pin(Dev::Deps::PackageId.new(integration: :brew, name: "cmake")).group == :build
    lockfile == Dev::Deps::Lockfile.new([
      dep("zlib", :brew, version: "1.3", source: "homebrew/core@0f1ba9ea"),
      dep("cmake", :brew, group: :build, version: "4.4.4", source: "homebrew/core@0f1ba9ea"),
    ])
  end

  test "the file is one deps.lock, sections by integration, pins keyed by name, scope attributes beside the version" do
    Given "pins across groups, two under one name, one env-scoped"
    @service.write(Dev::Deps::Lockfile.new([
      dep("zlib", :cmake, version: "1.3.1"),
      dep("zlib", :brew, version: "1.3"),
      dep("cmake", :brew, group: :build, version: "3.31.4"),
      dep("powershell", :brew, group: :build, version: "7.4.0", metadata: { "env" => "ci", "tap" => "d3mlabs/d3mlabs" }),
    ]))
    yaml = YAML.safe_load(lock_text)

    Expect "the header names the verb; the payload is pure pins"
    lock_text.start_with?("# Generated by dev. Do not edit.\n# Edit dependencies.rb and run dev deps update to change.\n\n")
    yaml.keys == ["cmake", "brew"]
    yaml["cmake"]["zlib"]["version"] == "1.3.1"
    yaml["brew"]["zlib"]["version"] == "1.3"
    !yaml["cmake"]["zlib"].key?("integration")
    yaml["brew"]["cmake"]["group"] == "build"
    yaml["brew"]["powershell"] == { "group" => "build", "version" => "7.4.0", "env" => "ci", "tap" => "d3mlabs/d3mlabs" }
    !yaml.key?("env")
    !File.exist?(File.join(@dir, "build-deps.lock"))
  end

  test "the file records nothing about the manifest or the resolution: no digest, no unkeepable note, no post_install" do
    Given "a steam branch tip beside a sourced formula, one with a post_install hook"
    @service.write(Dev::Deps::Lockfile.new([
      dep("zlib", :brew, version: "1.3", source: "homebrew/core@0f1ba9ea"),
      dep("SatisfactoryServer", :steam, version: "15400000", metadata: { "app" => "1690800", "branch" => "public" }),
      dep("gtest", :cmake, group: :test, version: "v1.17.0", source: "a" * 40, metadata: { "repo" => "https://github.com/google/googletest" })
        .with(post_install: ->(_dep, _root) {}),
    ]))

    Expect
    lock_text.lines.count { |line| line.start_with?("#") } == 2
    !lock_text.include?("post_install")
    @service.read.unkeepable.map(&:name) == ["SatisfactoryServer"]
    @service.read.pin(Dev::Deps::PackageId.new(integration: :cmake, name: "gtest")).post_install.nil?
  end

  test "a lock that pins nothing is no file: reading an empty directory is the empty lock, writing the empty lock removes the file" do
    Given "a written lock"
    @service.write(Dev::Deps::Lockfile.new([dep("boost", :cmake)]))

    When "writing the empty lock"
    @service.write(Dev::Deps::Lockfile::EMPTY)

    Then
    !@service.exists?
    @service.read == Dev::Deps::Lockfile::EMPTY
    Dev::Deps::LockfileStore.new(dir: Dir.mktmpdir("empty-")).read == Dev::Deps::Lockfile::EMPTY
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

  test "read lifts a brew pin's source from the tap commit a lock written before sources recorded" do
    Given "a lock as an older dev wrote it: tap commits in metadata, no source anywhere"
    File.write(File.join(@dir, "deps.lock"), <<~YAML)
      brew:
        cmake: { group: build, version: 4.4.4, tap_commit: 0f1ba9ea }
        xcodes: { group: app, version: 1.6.1, tap: xcodesorg/made, tap_commit: 0f1ba9ea }
        docker: { group: app, version: 4.4.4 }
      pip:
        kimimaro: { group: app, version: 5.8.5 }
    YAML

    When "reading"
    sources = @service.read.pins.to_h { |pin| [pin.name, pin.source] }

    Then "a core formula's source is core at its commit, a tapped one its tap's; a pin without a commit, and a pip pin, have none"
    sources == { "cmake" => "homebrew/core@0f1ba9ea", "xcodes" => "xcodesorg/made@0f1ba9ea", "docker" => nil, "kimimaro" => nil }
  end

  test "read accepts the legacy flat format, name-keyed with the integration in the value" do
    # Migration shim: delete this test with the legacy read path once every
    # consumer repo's lockfiles have been rewritten by dev deps update (issue #146).
    Given "a lock in the pre-nested format"
    File.write(File.join(@dir, "deps.lock"), <<~YAML)
      boost:
        integration: cmake
        group: app
        version: 1.90.0
        hash: SHA256=deadbeef
      ccache:
        integration: brew
        group: build
        version: 4.10.2
        env: ci
    YAML

    When "reading"
    lockfile = @service.read

    Then "every entry parses with its recorded integration"
    lockfile.pin(Dev::Deps::PackageId.new(integration: :cmake, name: "boost")).version == "1.90.0"
    lockfile.pin(Dev::Deps::PackageId.new(integration: :brew, name: "ccache")).metadata["env"] == "ci"
  end

  test "write removes a retired build-deps.lock beside the deps.lock it writes" do
    Given "a checkout last locked by a dev that wrote two files"
    File.write(File.join(@dir, "build-deps.lock"), "brew:\n  cmake: { group: build, version: '3.31' }\n")

    When "re-locking"
    @service.write(Dev::Deps::Lockfile.new([dep("cmake", :brew, group: :build, version: "3.31.4")]))

    Then "the retired file is gone and the pin is in deps.lock"
    !File.exist?(File.join(@dir, "build-deps.lock"))
    @service.read.pins.map(&:name) == ["cmake"]
  end

  test "read refuses a checkout that still carries build-deps.lock; read_for_relock reads deps.lock beside it so the re-lock can run" do
    Given "a deps.lock beside a retired build-deps.lock"
    File.write(File.join(@dir, "deps.lock"), "cmake:\n  boost: { group: app, version: '1.90.0' }\n")
    File.write(File.join(@dir, "build-deps.lock"), "brew:\n  cmake: { group: build, version: '3.31' }\n")

    When "reading"
    error = assert_raises(Dev::Deps::LockfileStore::RetiredBuildLockError) { @service.read }

    Then "the refusal names the file and the command that folds it in; the relock read returns deps.lock's pins alone"
    error.message.include?("build-deps.lock")
    error.message.include?("dev deps update")
    @service.read_for_relock.pins.map(&:name) == ["boost"]
  end
end

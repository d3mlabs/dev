# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/admission"
require "dev/lifecycle"
require "support/lifecycle_fixtures"
require "fileutils"
require "json"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ManifestTest < Minitest::Test
  include LifecycleFixtures

  NOON = Time.utc(2026, 11, 4, 12, 0, 0)
  CLEAN = Dev::Lifecycle::GitState.new(sha: "3f2a1c9d8e7b", dirty: false)
  # The on-disk shape of a well-formed artifact manifest; the malformed
  # table perturbs one key at a time (Where rows evaluate in class scope,
  # so this is a constant, duplicated per row).
  DOCUMENT = {
    "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
    "build" => "cellbound-3d-win64-dev",
    "sha" => "3f2a1c9d8e7b",
    "dirty" => false,
    "packaged_at" => "2026-11-04T12:00:00Z",
    "builder" => "script",
    "builder_version" => nil,
    "build_id" => "1.2.0+3f2a1c9d8e7b",
    "archive" => "cellbound-3d-win64-dev.zip",
    "archive_sha256" => "ab" * 32,
  }.freeze

  test "Stamp.now records the schema, this dev's version and the instant in UTC" do
    When
    stamp = Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: Time.new(2026, 11, 4, 7, 0, 0, "-05:00"))

    Then
    stamp.schema == Dev::Lifecycle::Manifest::SCHEMA
    stamp.to_json_hash == { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" }
    Dev::Lifecycle::Manifest::Stamp.from_json_hash(stamp.to_json_hash).to_json_hash == stamp.to_json_hash
  end

  test "Stamp.now defaults to the running dev's version" do
    Expect
    Dev::Lifecycle::Manifest::Stamp.now.dev_version == Dev::Version.current
  end

  test "an artifact manifest round-trips through build-id.json in its directory" do
    Given "a manifest and an empty artifact directory"
    dir = Pathname(Dir.mktmpdir("manifest-"))
    manifest = artifact_manifest

    When "written, then read back against the same targets"
    manifest.write(dir)
    read = Dev::Lifecycle::Manifest::Artifact.read(dir, targets: all_declarations)
    document = JSON.parse((dir / "build-id.json").read)

    Then "the file is the flat, string-keyed shape, and the value is equal"
    read == manifest
    read.target == target("cellbound-3d-win64-dev")
    read.state == CLEAN
    read.packaged_at == NOON
    read.builder == "script"
    read.builder_version.nil?
    read.build_id == Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b")
    read.archive == "cellbound-3d-win64-dev.zip"
    read.archive_sha256 == "ab" * 32
    read.file_name == "build-id.json"
    document.keys == [
      "stamp", "build", "sha", "dirty", "packaged_at", "builder", "builder_version", "build_id", "archive", "archive_sha256",
    ]
    document["build"] == "cellbound-3d-win64-dev"
    document["dirty"] == false
    document["stamp"]["schema"] == 1

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an artifact is current only when packaged from a clean tree that is the tree now: packaged #{packaged.inspect}, now #{now.inspect}" do
    Given
    manifest = artifact_manifest(state: Dev::Lifecycle::GitState.new(sha: packaged[0], dirty: packaged[1]))

    Expect
    manifest.current?(Dev::Lifecycle::GitState.new(sha: now[0], dirty: now[1])) == current

    Where
    packaged                  | now                       | current
    ["3f2a1c9d8e7b", false]   | ["3f2a1c9d8e7b", false]   | true
    ["3f2a1c9d8e7b", false]   | ["3f2a1c9d8e7b", true]    | false
    ["3f2a1c9d8e7b", true]    | ["3f2a1c9d8e7b", true]    | false
    ["3f2a1c9d8e7b", false]   | ["aaaaaaaaaaaa", false]   | false
    [nil, true]               | [nil, true]               | false
  end

  test "an artifact is clean at a commit when packaged from a clean tree at it, whatever the tree now carries: packaged #{packaged.inspect}, at #{sha.inspect}" do
    Given
    manifest = artifact_manifest(state: Dev::Lifecycle::GitState.new(sha: packaged[0], dirty: packaged[1]))

    Expect
    manifest.clean_at?(sha) == clean

    Where
    packaged                  | sha              | clean
    ["3f2a1c9d8e7b", false]   | "3f2a1c9d8e7b"   | true
    ["3f2a1c9d8e7b", true]    | "3f2a1c9d8e7b"   | false
    ["3f2a1c9d8e7b", false]   | "aaaaaaaaaaaa"   | false
    ["3f2a1c9d8e7b", false]   | nil              | false
    [nil, true]               | nil              | false
  end

  test "a release manifest round-trips through release.json and is always current" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    manifest = Dev::Lifecycle::Manifest::Release.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      tag: "v1.2.0",
      sha: "3f2a1c9d8e7b",
      archives: [
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("cellbound-3d-win64-release"), name: "cellbound-3d-win64-release-1.2.0.zip",
          sha256: "cd" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"),
        ),
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("rspock"), name: "rspock-1.2.0.gem",
          sha256: "ef" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"),
        ),
      ],
    )

    When
    manifest.write(dir)
    read = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)
    document = JSON.parse((dir / "release.json").read)

    Then
    read == manifest
    read.tag == "v1.2.0"
    read.archives.map(&:name) == ["cellbound-3d-win64-release-1.2.0.zip", "rspock-1.2.0.gem"]
    read.archives.first.target == target("cellbound-3d-win64-release")
    read.file_name == "release.json"
    read.current?(CLEAN)
    read.current?(Dev::Lifecycle::GitState.new(sha: "other", dirty: true))
    document["archives"].first == {
      "build" => "cellbound-3d-win64-release", "name" => "cellbound-3d-win64-release-1.2.0.zip",
      "sha256" => "cd" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b", "exports" => [],
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # An archive's exported pins: a gh pin at its repository, a brew pin at
  # its tap, a registry pin with no coordinate locking two targets — each
  # carrying the pin it was locked at (source, integrity, the integration's
  # facts), so a consumer mints it without asking the universe.
  def exports
    [
      Dev::Lifecycle::Manifest::Release::Export.new(
        address: Dev::Deps::PackageAddress.new(integration: :gh, name: "ai-flow", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow")),
        version: "v1.1.2", targets: [],
        source: "0b19a372029d4df04fe663b61bc436fc0178c43a", digest: nil,
        metadata: { "repo" => "d3mlabs/ai-flow", "commit" => "0b19a372029d4df04fe663b61bc436fc0178c43a" },
      ),
      Dev::Lifecycle::Manifest::Release::Export.new(
        address: Dev::Deps::PackageAddress.new(integration: :brew, name: "jq", coordinate: Dev::Deps::TapName.new(name: "homebrew/core")),
        version: "1.7.1", targets: [],
        source: "homebrew/core@abc123", digest: nil,
        metadata: { "tap" => "homebrew/core", "tap_commit" => "abc123", "format" => "bottle", "platforms" => { "arm64_tahoe" => { "hash" => "SHA256=64e1" } } },
      ),
      Dev::Lifecycle::Manifest::Release::Export.new(
        address: Dev::Deps::PackageAddress.new(integration: :ficsit, name: "SML"),
        version: "3.11.1", targets: ["SML-win64", "SML-server-linux64"],
        source: nil, digest: "SHA256=aa",
        metadata: { "targets" => { "SML-win64" => { "hash" => "SHA256=aa" }, "SML-server-linux64" => { "hash" => "SHA256=bb" } } },
      ),
    ]
  end

  test "an archive's exports round-trip through release.json: each pin's address (coordinate keyed by kind), version and locked targets, and the carried pin — source, hash, metadata" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    manifest = Dev::Lifecycle::Manifest::Release.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      tag: "v1.2.0",
      sha: "3f2a1c9d8e7b",
      archives: [
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("cellbound-3d-win64-release"), name: "cellbound-3d-win64-release-1.2.0.zip",
          sha256: "cd" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"), exports:,
        ),
      ],
    )

    When
    manifest.write(dir)
    read = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)
    document = JSON.parse((dir / "release.json").read)

    Then
    read == manifest
    read.archives.first.exports == exports
    exports.all?(&:carried?)
    document["archives"].first["exports"] == [
      { "integration" => "gh", "name" => "ai-flow", "coordinate" => { "repo" => "d3mlabs/ai-flow" }, "version" => "v1.1.2", "targets" => [],
        "source" => "0b19a372029d4df04fe663b61bc436fc0178c43a", "metadata" => { "repo" => "d3mlabs/ai-flow", "commit" => "0b19a372029d4df04fe663b61bc436fc0178c43a" } },
      { "integration" => "brew", "name" => "jq", "coordinate" => { "tap" => "homebrew/core" }, "version" => "1.7.1", "targets" => [],
        "source" => "homebrew/core@abc123",
        "metadata" => { "tap" => "homebrew/core", "tap_commit" => "abc123", "format" => "bottle", "platforms" => { "arm64_tahoe" => { "hash" => "SHA256=64e1" } } } },
      { "integration" => "ficsit", "name" => "SML", "version" => "3.11.1", "targets" => ["SML-win64", "SML-server-linux64"],
        "hash" => "SHA256=aa", "metadata" => { "targets" => { "SML-win64" => { "hash" => "SHA256=aa" }, "SML-server-linux64" => { "hash" => "SHA256=bb" } } } },
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an export written as a coordinate — before exports carried the pin — still reads: address, version and targets, carrying nothing" do
    Given "a release.json whose export has no pin facts"
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate({
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [{
        "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => "ef" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b",
        "exports" => [{ "integration" => "brew", "name" => "jq", "coordinate" => { "tap" => "homebrew/core" }, "version" => "1.7.1", "targets" => [] }],
      }],
    }))

    When
    export = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations).archives.first.exports.first

    Then "a coordinate export: a consumer resolves it against the universe as before"
    export == Dev::Lifecycle::Manifest::Release::Export.new(
      address: Dev::Deps::PackageAddress.new(integration: :brew, name: "jq", coordinate: Dev::Deps::TapName.new(name: "homebrew/core")),
      version: "1.7.1", targets: [],
    )
    !export.carried?
    export.to_json_hash == { "integration" => "brew", "name" => "jq", "coordinate" => { "tap" => "homebrew/core" }, "version" => "1.7.1", "targets" => [] }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a cask exports without a version — Homebrew names none — and reads back as the versionless pin it is; its entry has no version key" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    cask = Dev::Lifecycle::Manifest::Release::Export.new(
      address: Dev::Deps::PackageAddress.new(integration: :cask, name: "cursor-cli"),
      version: nil, targets: [], metadata: { "cask" => true },
    )
    manifest = Dev::Lifecycle::Manifest::Release.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      tag: "v1.2.0",
      sha: "3f2a1c9d8e7b",
      archives: [
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("rspock"), name: "rspock-1.2.0.gem",
          sha256: "ef" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"), exports: [cask],
        ),
      ],
    )

    When
    manifest.write(dir)
    read = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)
    document = JSON.parse((dir / "release.json").read)

    Then
    read.archives.first.exports == [cask]
    document["archives"].first["exports"] == [{ "integration" => "cask", "name" => "cursor-cli", "targets" => [], "metadata" => { "cask" => true } }]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # What an archive carries for the integrations (dev#916): the pins of a
  # carried target's exported group, placement kept — a tool held on one
  # host installs on that host alone.
  XCODES = Dev::Lifecycle::Manifest::Release::Export.new(
    address: Dev::Deps::PackageAddress.new(integration: :brew, name: "xcodes", coordinate: Dev::Deps::TapName.new(name: "xcodesorg/made")),
    version: "1.6.2", targets: [],
    source: "xcodesorg/made@def456", digest: nil,
    metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] }, "needed_by" => ["xcode"] },
  )
  WWISE_CLI = Dev::Lifecycle::Manifest::Release::Export.new(
    address: Dev::Deps::PackageAddress.new(integration: :gh, name: "wwise-cli", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/wwise-cli")),
    version: "v0.3.0", targets: [],
    source: "9a8b", digest: nil, metadata: { "repo" => "d3mlabs/wwise-cli", "commit" => "9a8b" },
  )

  def carried
    Dev::Lifecycle::Manifest::Release::CarriedExports.new({ xcode: [XCODES], wwise: [WWISE_CLI] })
  end

  test "an archive's carries round-trip through release.json under their groups, apart from its exports; a consumer of the archive's exports never sees them" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    manifest = Dev::Lifecycle::Manifest::Release.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      tag: "v1.2.0",
      sha: "3f2a1c9d8e7b",
      archives: [
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("rspock"), name: "rspock-1.2.0.gem",
          sha256: "ef" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"), exports: [exports.fetch(0)], carries: carried,
        ),
      ],
    )

    When
    manifest.write(dir)
    read = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)
    document = JSON.parse((dir / "release.json").read)

    Then
    read == manifest
    read.archives.first.carries == carried
    !read.archives.first.carries.empty?
    read.archives.first.exports == [exports.fetch(0)]
    Dev::Lifecycle::Manifest::Release.exported_pins(document) == [exports.fetch(0)]
    document["archives"].first["carries"] == {
      "xcode" => [{ "integration" => "brew", "name" => "xcodes", "coordinate" => { "tap" => "xcodesorg/made" }, "version" => "1.6.2", "targets" => [],
                    "source" => "xcodesorg/made@def456",
                    "metadata" => { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] }, "needed_by" => ["xcode"] } }],
      "wwise" => [{ "integration" => "gh", "name" => "wwise-cli", "coordinate" => { "repo" => "d3mlabs/wwise-cli" }, "version" => "v0.3.0", "targets" => [],
                    "source" => "9a8b", "metadata" => { "repo" => "d3mlabs/wwise-cli", "commit" => "9a8b" } }],
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an archive's deps — what its build installs at a destination — round-trip through release.json apart from its exports; an entry without the key reads as installing nothing, and nothing is written for none" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    manifest = Dev::Lifecycle::Manifest::Release.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      tag: "v1.2.0",
      sha: "3f2a1c9d8e7b",
      archives: [
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("rspock"), name: "rspock-1.2.0.gem",
          sha256: "ef" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"), exports: [], deps: [XCODES],
        ),
        Dev::Lifecycle::Manifest::Release::Archive.new(
          target: target("cellbound-3d-win64-release"), name: "cellbound-3d-win64-release-1.2.0.zip",
          sha256: "cd" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"),
        ),
      ],
    )

    When
    manifest.write(dir)
    read = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)
    document = JSON.parse((dir / "release.json").read)

    Then
    read == manifest
    read.archives.fetch(0).deps == [XCODES]
    read.archives.fetch(1).deps == []
    Dev::Lifecycle::Manifest::Release.exported_pins(document) == []
    document["archives"].fetch(0)["deps"] == [XCODES.to_json_hash]
    !document["archives"].fetch(1).key?("deps")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "carried exports read back as the pins dev locked, each in its group, a `needed_by` line as the pin's admission — what the installed dev's needs table is built from" do
    Expect
    carried.pins == [
      Dev::Deps::Dependency.new(
        name: "xcodes", integration: :brew, group: :xcode, version: "1.6.2", hash: nil, source: "xcodesorg/made@def456",
        metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] } },
        admissions: [Dev::Deps::Admission::ByNeed.new(integration: :xcode)],
      ),
      Dev::Deps::Dependency.new(
        name: "wwise-cli", integration: :gh, group: :wwise, version: "v0.3.0", hash: nil, source: "9a8b",
        metadata: { "repo" => "d3mlabs/wwise-cli", "commit" => "9a8b" },
      ),
    ]
    carried.pins.first.environments == Set[Dev::Deps::Environment::Host.new(os: :darwin)]
  end

  test "carried exports render to a sidecar document and read back from it whole" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    path = dir / Dev::Lifecycle::Manifest::Release::CarriedExports::FILE_NAME

    When
    path.write(carried.render)

    Then
    path.basename.to_s == "carried-exports.json"
    carried.render.end_with?("\n")
    Dev::Lifecycle::Manifest::Release::CarriedExports.read(path) == carried
    Dev::Lifecycle::Manifest::Release::CarriedExports.none.empty?
    Dev::Lifecycle::Manifest::Release::CarriedExports.none.pins == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an archive carrying nothing writes no carries key, and one written before archives carried reads as carrying nothing" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate({
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [{ "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => "ef" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b", "exports" => [] }],
    }))

    When
    entry = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations).archives.first

    Then
    entry.carries == Dev::Lifecycle::Manifest::Release::CarriedExports.none
    entry.carries.empty?
    !entry.to_json_hash.key?("carries")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "malformed carries are refused as the manifest's reader maps them — #{what}" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate({
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [{ "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => "ef" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b", "carries" => carries }],
    }))

    When
    Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MalformedManifestError)
    error.message.include?(said)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    what                  | carries                                                   | said
    "not an object"       | [{ "integration" => "brew" }]                             | "carries: expected an object"
    "a group not a list"  | { "xcode" => { "integration" => "brew" } }                | "carries: xcode: expected a list"
    "a malformed export"  | { "xcode" => [{ "integration" => "brew", "name" => "xcodes", "targets" => [] }] } | "version"
  end

  test "malformed deps are refused as the manifest's reader maps them" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate({
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [{ "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => "ef" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b", "deps" => { "integration" => "brew" } }],
    }))

    When
    Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MalformedManifestError)
    error.message.include?("deps: expected a list")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a release.json written before archives carried exports reads as exporting nothing" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate({
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [{ "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => "ef" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b" }],
    }))

    When
    read = Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)

    Then
    read.archives.first.exports == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the exported pins of a foreign release.json are read without its target grammar: the union over its archives, each pin once" do
    Given "two archives of one lock, which export the same pins; one more exports another"
    one, two, three = exports
    document = {
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [
        { "build" => "snappy-win64", "name" => "snappy-win64-1.2.0.zip", "sha256" => "cd" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b",
          "exports" => [one.to_json_hash, two.to_json_hash] },
        { "build" => "snappy-linux64", "name" => "snappy-linux64-1.2.0.zip", "sha256" => "ce" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b",
          "exports" => [one.to_json_hash, two.to_json_hash] },
        { "build" => "snappy-tools", "name" => "snappy-tools-1.2.0.zip", "sha256" => "cf" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b",
          "exports" => [three.to_json_hash] },
        { "build" => "snappy-docs", "name" => "snappy-docs-1.2.0.zip", "sha256" => "d0" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b" },
      ],
    }

    When
    read = Dev::Lifecycle::Manifest::Release.exported_pins(document)

    Then
    read == [one, two, three]
  end

  test "a malformed export is refused as the manifest's reader maps it — #{what}" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate({
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b",
      "archives" => [{ "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => "ef" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b", "exports" => exports }],
    }))

    When
    Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MalformedManifestError)
    error.message.include?(said)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    what                        | exports                                                                                              | said
    "not a list"                | { "integration" => "gh" }                                                                            | "exports: expected a list"
    "no version, not a cask"    | [{ "integration" => "gh", "name" => "ai-flow", "targets" => [] }]                                    | "version"
    "targets not a list"        | [{ "integration" => "gh", "name" => "ai-flow", "version" => "v1", "targets" => "ai-flow" }]          | "targets: expected a list"
    "a coordinate of no kind"   | [{ "integration" => "gh", "name" => "ai-flow", "version" => "v1", "targets" => [], "coordinate" => { "slug" => "a/b" } }] | "expected one key of tap, repo, git, url, image, steam"
    "metadata not an object"    | [{ "integration" => "gh", "name" => "ai-flow", "version" => "v1", "targets" => [], "metadata" => "repo" }] | "metadata: expected an object"
  end

  test "reading a directory without the file is a missing manifest" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))

    When
    Dev::Lifecycle::Manifest::Artifact.read(dir, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MissingManifestError)
    error.message.include?("no build-id.json")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a file that is not this manifest is malformed, naming the file and the fault: #{fault}" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "build-id.json").write(content)

    When
    Dev::Lifecycle::Manifest::Artifact.read(dir, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MalformedManifestError)
    error.message.include?("build-id.json")
    error.message.include?(fragment)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    fault                               | content                                                            | fragment
    "bad JSON"                          | "{not json"                                                        | "expected object key"
    "not an object"                     | "[1, 2]"                                                           | "expected a JSON object"
    "a missing key"                     | JSON.generate(DOCUMENT.reject { |key, _| key == "archive" })       | "archive"
    "a build no longer declared"        | JSON.generate(DOCUMENT.merge("build" => "opencell-win64"))         | "names no declared target"
    "a build outside its target's axes" | JSON.generate(DOCUMENT.merge("build" => "cellbound-3d-macos-dev")) | "does not declare platform 'macos'"
    "an unreadable instant"             | JSON.generate(DOCUMENT.merge("packaged_at" => "noon"))             | "noon"
    "a malformed build id"    | JSON.generate(DOCUMENT.merge("build_id" => "1.2.0"))         | "not a build id"
    "a malformed stamp"       | JSON.generate(DOCUMENT.merge("stamp" => {}))                 | "schema"
  end

  test "a release fact round-trips through <target>-<version>.release.json, named for its build and tag, and is always current" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    fact = Dev::Lifecycle::Manifest::ReleaseFact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      tag: "v1.2.0",
      archive: Dev::Lifecycle::Manifest::Release::Archive.new(
        target: target("cellbound-3d-win64-release"), name: "cellbound-3d-win64-release-1.2.0.zip",
        sha256: "cd" * 32, build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"),
      ),
    )

    When
    fact.write(dir)
    read = Dev::Lifecycle::Manifest::ReleaseFact.read(dir / fact.file_name, targets: all_declarations)
    document = JSON.parse((dir / "cellbound-3d-win64-release-1.2.0.release.json").read)

    Then
    fact.file_name == "cellbound-3d-win64-release-1.2.0.release.json"
    Dev::Lifecycle::Manifest::ReleaseFact.file_name_for(target("cellbound-3d-win64-release"), Dev::Lifecycle::ReleaseTag.new("1.2.0")) == fact.file_name
    read == fact
    read.tag == "v1.2.0"
    read.archive.target == target("cellbound-3d-win64-release")
    read.current?(CLEAN)
    read.current?(Dev::Lifecycle::GitState.new(sha: "other", dirty: true))
    document == {
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0",
      "archive" => { "build" => "cellbound-3d-win64-release", "name" => "cellbound-3d-win64-release-1.2.0.zip", "sha256" => "cd" * 32, "build_id" => "1.2.0+3f2a1c9d8e7b", "exports" => [] },
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a release fact whose archive is not an object is malformed" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    path = dir / "rspock-1.2.0.release.json"
    path.write(JSON.generate(
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "archive" => "rspock-1.2.0.gem",
    ))

    When
    Dev::Lifecycle::Manifest::ReleaseFact.read(path, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MalformedManifestError)
    error.message.include?("archive: expected an object")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a release manifest whose archives are not a list is malformed" do
    Given
    dir = Pathname(Dir.mktmpdir("manifest-"))
    (dir / "release.json").write(JSON.generate(
      "stamp" => { "schema" => 1, "dev_version" => "0.7.2", "written_at" => "2026-11-04T12:00:00Z" },
      "tag" => "v1.2.0", "sha" => "abc", "archives" => "none",
    ))

    When
    Dev::Lifecycle::Manifest::Release.read(dir, targets: all_declarations)

    Then
    error = raises(Dev::Lifecycle::Manifest::MalformedManifestError)
    error.message.include?("archives: expected a list")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  private

  def artifact_manifest(state: CLEAN)
    Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
      target: target("cellbound-3d-win64-dev"),
      state: state,
      packaged_at: NOON,
      builder: "script",
      builder_version: nil,
      build_id: Dev::Lifecycle::BuildId.new("1.2.0+3f2a1c9d8e7b"),
      archive: "cellbound-3d-win64-dev.zip",
      archive_sha256: "ab" * 32,
    )
  end
end

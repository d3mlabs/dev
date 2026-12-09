# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/gh_repository"
require "dev/deps/lockfile_store"
require "dev/deps/repository"
require "dev/deps/url_repository"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# What a build's archive exports to a consumer of the release, read from a
# real deps.lock in a temp project: the pins of the groups the target
# exports, each at the address its repository reads back from the pin.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ExportedPinsTest < Minitest::Test
  DECLARATION = Dev::Lifecycle::TargetDeclaration
  BUILDER = Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
  EXPORT = Dev::Lifecycle::Manifest::Release::Export
  ADDRESS = Dev::Deps::PackageAddress

  # A lock across the regimes: a gh pin and a versionless cask in the root
  # group, a ruby and a gem under it there too, a ficsit mod locking two
  # targets and an image in `runtime`, a url pin in `build`.
  LOCK = <<~YAML
    gh:
      ai-flow:
        group: project
        version: v1.1.2
        source: 0b19a372029d4df04fe663b61bc436fc0178c43a
        repo: d3mlabs/ai-flow
        commit: 0b19a372029d4df04fe663b61bc436fc0178c43a
    cask:
      cursor-cli:
        group: project
        cask: true
    ruby:
      ruby:
        group: project
        version: 4.0.6
        tap: d3mlabs/d3mlabs
    bundler:
      rspock:
        group: project
        version: 1.4.0
    ficsit:
      SML:
        group: runtime
        version: 3.11.1
        targets:
          SML-win64:
            hash: SHA256=aa
          SML-server-linux64:
            hash: SHA256=bb
    image:
      snappy-linux:
        group: runtime
        version: sha256:cc
        from: ghcr.io/d3mlabs/base
    url:
      sdk:
        group: build
        version: 2.0.0
        url: https://example.com/sdk-2.0.0.tar.gz
  YAML

  def setup
    @root = Pathname(Dir.mktmpdir("exported-pins-"))
    (@root / "deps.lock").write(LOCK)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # lib exports the root group and runtime; app builds on lib with its
  # own build deps; tools exports the toolchain's group.
  def declarations
    [
      DECLARATION.new(name: "lib", builder: BUILDER, exports: [:project, :runtime]),
      DECLARATION.new(name: "app", builder: BUILDER, depends_on: ["lib"], exports: []),
      DECLARATION.new(name: "tools", builder: BUILDER, exports: [:build]),
    ]
  end

  def target(name)
    Dev::Lifecycle::Target.parse(name, declarations)
  end

  def lock_groups
    Dev::Deps::LockfileStore.new(dir: @root).read.integrations_by_group
  end

  def repositories
    { gh: Dev::Deps::GhRepository.new, ficsit: Dev::Deps::Repository.new, url: Dev::Deps::UrlRepository.new }
  end

  def exported_pins(closure: Dev::Lifecycle::Closure.new(declarations:, lock_groups:))
    Dev::Lifecycle::ExportedPins.new(closure:, lock_store: Dev::Deps::LockfileStore.new(dir: @root), repositories:)
  end

  AI_FLOW = EXPORT.new(
    address: ADDRESS.new(integration: :gh, name: "ai-flow", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow")),
    version: "v1.1.2", targets: [],
  )
  SML = EXPORT.new(address: ADDRESS.new(integration: :ficsit, name: "SML"), version: "3.11.1", targets: ["SML-win64", "SML-server-linux64"])
  SDK = EXPORT.new(
    address: ADDRESS.new(integration: :url, name: "sdk", coordinate: Dev::Deps::Url.new(url: "https://example.com/sdk-2.0.0.tar.gz")),
    version: "2.0.0", targets: [],
  )

  test "the pins of the groups a target exports, each at its address, version and locked targets, in lock order — never the interpreter, a gem under it, the image, nor a versionless pin a consumer could not lock" do
    Expect
    exported_pins.exports(target("lib")) == [AI_FLOW, SML]
  end

  test "a target exporting nothing of its own still exports what the targets it builds on export: the artifact carries theirs" do
    Expect
    exported_pins.exports(target("app")) == [AI_FLOW, SML]
  end

  test "a group named only in deps never exports; one named in exports does whichever group it is" do
    Expect
    exported_pins.exports(target("tools")) == [SDK]
  end

  test "asked while the graph is unbound (the lock was unreadable at load), the ask is refused naming the remediation" do
    When
    exported_pins(closure: nil).exports(target("lib"))

    Then
    error = raises(Dev::Lifecycle::ExportedPins::UnresolvedGraphError)
    error.message.include?("run `dev deps update`")
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/brew_publisher"
require "dev/deps/tap"
require "dev/lifecycle"
require "digest"
require "fileutils"
require "json"
require "pathname"
require "support/fake_gh"
require "time"
require "tmpdir"

# The brew publisher over a scripted clone of the tap (a TapClone mock
# answering `sync!`, `formula`, `commit!`, `push!` and `head`; the formula
# files themselves are real, at brew's place in the channel's scratch) and
# a scripted forge (FakeGh answers the asset urls). Two tests keep a real
# tap — a bare origin in a temp dir, cloned into the scratch — for the
# verdicts that are git's: the commit pushed, and the no-op that pushes
# nothing. The formulas are dev-core.rb's and dev.rb's shapes.
transform!(RSpock::AST::Transformation)
class Dev::Deps::BrewPublisherTest < Minitest::Test
  include SorbetHelper

  GIT = Dev::Lifecycle::Git
  TAG = Dev::Lifecycle::ReleaseTag.new("0.8.0")
  RELEASE_SHA = "3f2a1c9d8e7b4455"
  # The tap's commit as the scripted clone answers `head`.
  TAP_HEAD = "9c1e2b7a4d5f60718293a4b5c6d7e8f901234567"
  DOWNLOADS = "https://github.com/d3mlabs/dev/releases/download/v0.8.0"
  SOURCE_TARBALL = "https://github.com/d3mlabs/dev/archive/refs/tags/v0.7.13.tar.gz"
  OLD_SHA = "6e1217f48a323da2e4dd1fac4c7e7d761aa60b39b0e4f2afb784459d5fc1f493"
  RESOURCE_SHA = "e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35"

  DEV_CORE_FORMULA = <<~RUBY.freeze
    class DevCore < Formula
      desc "Find repo with dev.yml and run declared commands"
      url "#{SOURCE_TARBALL}"
      sha256 "#{OLD_SHA}"

      resource "cli-ui" do
        url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"
        sha256 "#{RESOURCE_SHA}"
      end
    end
  RUBY

  DEV_FORMULA = <<~RUBY.freeze
    class Dev < Formula
      desc "D3mlabs deployment of the dev CLI"
      url "#{SOURCE_TARBALL}"
      sha256 "#{OLD_SHA}"

      depends_on "d3mlabs/d3mlabs/dev-core"
    end
  RUBY

  def setup
    @workspace = Pathname(Dir.mktmpdir("brew-publisher-"))
    @origin = @workspace / "homebrew-d3mlabs.git"
    @scratch = @workspace / "store" / ".brew"
    @project = @workspace / "project"
    @project.mkpath
    @tap = Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs")
    @targets = [
      Dev::Lifecycle::TargetDeclaration.new(name: "dev-core", desc: "The org-blank tool"),
      Dev::Lifecycle::TargetDeclaration.new(name: "dev", desc: "The d3mlabs deployment"),
    ]
  end

  def teardown
    FileUtils.rm_rf(@workspace)
    super
  end

  # Where the publisher keeps the tap's clone: brew's own layout under the scratch.
  def clone_dir
    @scratch / "d3mlabs" / "homebrew-d3mlabs"
  end

  # A formula of the clone as the scripted clone answers it: the real
  # file at brew's place in the scratch, written when +contents+ is given,
  # absent otherwise (a formula the tap has none of).
  def formula_file(name, contents = nil)
    path = clone_dir / "Formula" / "#{name}.rb"
    path.dirname.mkpath
    path.write(contents) if contents
    Dev::Deps::FormulaFile.new(path:)
  end

  # The tap on a bare origin in the workspace, both formulas at the source
  # tarball, with the publisher's clone of it made ahead in the scratch so
  # the commit has an identity — as the operator's clone would through
  # their global git config. Returns the tap, by its file:// url.
  def real_tap
    seed = @workspace / "seed"
    GIT.new(root: @workspace).capture(["init", "-q", "--bare", "-b", "main", @origin.to_s])
    (seed / "Formula").mkpath
    (seed / "Formula" / "dev-core.rb").write(DEV_CORE_FORMULA)
    (seed / "Formula" / "dev.rb").write(DEV_FORMULA)
    git = GIT.new(root: seed)
    git.capture(["init", "-q", "-b", "main"])
    git.capture(["config", "user.name", "t"])
    git.capture(["config", "user.email", "t@t"])
    git.capture(["add", "."])
    git.capture(["commit", "-q", "-m", "dev: 0.7.13"])
    git.capture(["remote", "add", "origin", @origin.to_s])
    git.capture(["push", "-q", "-u", "origin", "main"])
    clone_dir.parent.mkpath
    GIT.new(root: clone_dir.parent).capture(["clone", "-q", "file://#{@origin}", clone_dir.basename.to_s])
    GIT.new(root: clone_dir).capture(["config", "user.name", "t"])
    GIT.new(root: clone_dir).capture(["config", "user.email", "t@t"])
    Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs", url: "file://#{@origin}")
  end

  def channel(options: {})
    Dev::Lifecycle::Channel.new(
      name: "brew", desc: "The tap", accepts: @targets.map { |target| Dev::Lifecycle::TargetPattern.new(declaration: target) },
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "brew"), options:,
    )
  end

  # dev-core.rb once its install opts in to dev's render (dev#914): the
  # gem vendoring stays the author's, the region is dev's.
  OPTED_IN_FORMULA = <<~RUBY.freeze
    class DevCore < Formula
      desc "Find repo with dev.yml and run declared commands"
      url "#{SOURCE_TARBALL}"
      sha256 "#{OLD_SHA}"

      def install
        ENV["GEM_HOME"] = libexec
        # dev:install
        (libexec/"dev").install "bin", "lib"
        # dev:end
        bin.install_symlink libexec/"dev/bin/dev"
      end
    end
  RUBY

  # The hand-written line OPTED_IN_FORMULA's install region holds.
  HAND_WRITTEN_REGION = "    (libexec/\"dev\").install \"bin\", \"lib\"\n"

  # As rendered into OPTED_IN_FORMULA, at the markers' indent.
  RENDERED_REGION = <<~RUBY.gsub(/^/, "    ").freeze
    # rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten
    (libexec/"dev-core").install Dir["*"]
    bin.install_symlink libexec/"dev-core/bin/dev"
  RUBY

  # A formula's text once pointed at a shipment's asset.
  def pointed_at(text, shipment)
    text.sub(SOURCE_TARBALL, "#{DOWNLOADS}/#{shipment.name}-0.8.0.zip").sub(OLD_SHA, shipment.archive_sha256)
  end

  # A zip holding +entries+ (paths → contents), as `dev release` packs one.
  def zip_bytes(entries)
    Dir.mktmpdir("brew-publisher-zip-") do |dir|
      root = Pathname(dir)
      entries.each do |path, contents|
        (root / path).dirname.mkpath
        (root / path).write(contents)
      end
      out = @workspace / "zips" / "#{entries.keys.join.hash.abs}.zip"
      out.dirname.mkpath
      system("zip", "-q", "-r", out.to_s, *entries.keys.map { |path| path.split("/").first }.uniq, chdir: dir, exception: true)
      out.binread
    end
  end

  def release_shipment(build_name, bytes: "zip of #{build_name}", carries: Dev::Lifecycle::Manifest::Release::CarriedExports.none, deps: [])
    target = Dev::Lifecycle::Target.parse(build_name, @targets)
    name = "#{build_name}-0.8.0.zip"
    archive = @workspace / "store" / ".releases" / "v0.8.0" / name
    archive.dirname.mkpath
    archive.write(bytes)
    entry = Dev::Lifecycle::Manifest::Release::Archive.new(
      target:, name:, sha256: Digest::SHA256.hexdigest(bytes), build_id: Dev::Lifecycle::BuildId.new("0.8.0+#{RELEASE_SHA[0, 12]}"), carries:, deps:,
    )
    Dev::Lifecycle::Shipment.of_release(entry, archive:, tag: TAG, sha: RELEASE_SHA)
  end

  # A pin as the release entry's `deps` records it: whole, placement kept.
  def export(integration, name, version: "1.0", digest: nil, metadata: {})
    Dev::Deps::PublishedPin.new(
      address: Dev::Deps::PackageAddress.new(integration:, name:), version:, targets: [], digest:, metadata:,
    )
  end

  def store_shipment(build_name)
    dir = @workspace / "store" / build_name
    dir.mkpath
    (dir / "#{build_name}.zip").write("zip")
    manifest = Dev::Lifecycle::Manifest::Artifact.new(
      stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.13", now: Time.utc(2026, 11, 8, 12, 0, 0)),
      target: Dev::Lifecycle::Target.parse(build_name, @targets),
      state: Dev::Lifecycle::GitState.new(sha: "3f2a1c9d8e7b", dirty: false),
      packaged_at: Time.utc(2026, 11, 8, 12, 0, 0),
      builder: "script", builder_version: nil,
      build_id: Dev::Lifecycle::BuildId.new("0.7.13+3f2a1c9d8e7b"),
      archive: "#{build_name}.zip", archive_sha256: "ab" * 32,
    )
    Dev::Lifecycle::Shipment.of_artifact(Dev::Lifecycle::Artifact.new(dir:, manifest:), exports: [])
  end

  # A forge serving v0.8.0's two assets, answered once per lookup.
  def forge(lookups: 2)
    assets = ["dev-core", "dev"].map { |name| { "name" => "#{name}-0.8.0.zip", "url" => "#{DOWNLOADS}/#{name}-0.8.0.zip" } }
    gh = FakeGh.new(root: @project)
    lookups.times { gh.answers(["release", "view", "v0.8.0"], with: assets) }
    gh
  end

  # A publisher over a scripted clone; +made+ collects the (tap, dir)
  # pairs the publisher asks a clone for.
  def publisher(gh, clone, taps: [@tap], made: [])
    tap_clones = lambda do |tap, dir|
      made << [tap, dir]
      clone
    end
    Dev::Deps::BrewPublisher.new(project_root: @project, taps:, releases: Dev::Lifecycle::GithubReleases.new(gh:), tap_clones:)
  end

  # A publisher over dev's own clone, for the tests on a real tap.
  def real_publisher(gh, taps:)
    Dev::Deps::BrewPublisher.new(project_root: @project, taps:, releases: Dev::Lifecycle::GithubReleases.new(gh:))
  end

  def origin_git
    GIT.new(root: @origin)
  end

  def origin_formula(name)
    origin_git.capture(["show", "main:Formula/#{name}.rb"])
  end

  test "over a real tap, a release's archives point each formula of a build's name at that build's asset with release.json's digest, in one commit pushed to the tap" do
    Given "the tap on its origin with the clone in the scratch, and the forge serving both assets"
    tap = real_tap
    gh = forge
    core = release_shipment("dev-core")
    deployment = release_shipment("dev")

    When
    receipt = real_publisher(gh, taps: [tap]).publish([core, deployment], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "both formulas moved from the shared source tarball to their own asset, the resource untouched; the receipt is the tap's commit " \
         "with the upgrade line as its hint (what bin/release.rb closed on, dev#514) — the deployment alone, since it depends on " \
         "dev-core and brew upgrades a dependency with its dependent (dev#531); the urls the forge's answers"
    origin_formula("dev-core") == pointed_at(DEV_CORE_FORMULA, core)
    origin_formula("dev") == pointed_at(DEV_FORMULA, deployment)
    origin_formula("dev-core").include?(RESOURCE_SHA)
    origin_git.capture(["log", "--format=%s", "main"]).lines.map(&:strip) == ["dev-core, dev: 0.8.0", "dev: 0.7.13"]
    receipt == Dev::Lifecycle::Receipt.new(
      summary: "d3mlabs/d3mlabs@#{origin_git.capture(["rev-parse", "main"]).strip[0, 12]}: dev-core, dev → v0.8.0",
      hint: "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev",
    )
    gh.calls.map(&:argv).uniq == [["release", "view", "v0.8.0", "--json", "assets", "--jq", ".assets"]]
  end

  test "a formula that opts its install region in gets it rendered from the archive: the tree whole into libexec/<target>, one symlink per bin/ executable; the author's lines around the markers stay (dev#914)" do
    Given "dev-core.rb with the markers around a hand-written install, and an archive whose bin/ holds dev and a helper"
    clone = typed_mock(Dev::Deps::TapClone)
    formula = formula_file("dev-core", OPTED_IN_FORMULA)
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "bin/dev-helper" => "#!/bin/sh", "lib/dev.rb" => "", "VERSION" => "0.8.0"))

    When
    receipt = publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "the stable spec moved and the region holds the render; the symlink line names both executables, sorted; the formula is committed and pushed"
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    formula.path.read == pointed_at(OPTED_IN_FORMULA, core)
      .sub(HAND_WRITTEN_REGION, RENDERED_REGION.sub("bin/dev\"\n", "bin/dev\", libexec/\"dev-core/bin/dev-helper\"\n"))
    receipt.summary == "d3mlabs/d3mlabs@#{TAP_HEAD[0, 12]}: dev-core → v0.8.0"
    # The archive was read in the channel's scratch, beside the tap's clone.
    (@scratch / "archives" / "dev-core-0.8.0" / "bin" / "dev").file?
  end

  # What dev-core carries for the xcode integration: the xcodes pin, whole.
  XCODES_CARRIED = Dev::Lifecycle::Manifest::Release::CarriedExports.new({
    xcode: [
      Dev::Deps::PublishedPin.new(
        address: Dev::Deps::PackageAddress.new(integration: :brew, name: "xcodes", coordinate: Dev::Deps::TapName.new(name: "xcodesorg/made")),
        version: "1.6.2", targets: [], source: "xcodesorg/made@def456",
        metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] } },
      ),
    ],
  })

  test "a shipment carrying pins for the integrations gets them written beside the installed tree as the sidecar, the install region's one heredoc — what the installed dev builds its needs table from (dev#916)" do
    Given "dev-core.rb opted in, and dev-core's archive carrying the xcode integration's tooling"
    clone = typed_mock(Dev::Deps::TapClone)
    formula = formula_file("dev-core", OPTED_IN_FORMULA)
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""), carries: XCODES_CARRIED)

    When
    publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    text = formula.path.read

    Then "the sidecar is written after the tree, at the tree's root, as CarriedExports renders it; the symlinks follow"
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    text.include?(<<~RUBY.gsub(/^/, "    "))
      (libexec/"dev-core").install Dir["*"]
      (libexec/"dev-core/carried-exports.json").write <<~'JSON'
      #{XCODES_CARRIED.render.chomp.gsub(/^/, "  ")}
      JSON
      bin.install_symlink libexec/"dev-core/bin/dev"
    RUBY
    text.include?('"tap": "xcodesorg/made"')
    # Ruby reads the heredoc back as the document: the sidecar reads whole.
    Dev::Lifecycle::Manifest::Release::CarriedExports.from_json_hash(
      JSON.parse(text[/<<~'JSON'\n(.*?)\n\s*JSON\n/m, 1]),
    ) == XCODES_CARRIED
  end

  test "an archive with no bin/ renders the tree line alone" do
    Given
    clone = typed_mock(Dev::Deps::TapClone)
    formula = formula_file("dev-core", OPTED_IN_FORMULA)
    core = release_shipment("dev-core", bytes: zip_bytes("lib/dev.rb" => "", "VERSION" => "0.8.0"))

    When
    publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    formula.region(Dev::Deps::FormulaFile::Region::Install) == [
      "# rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten",
      '(libexec/"dev-core").install Dir["*"]',
    ]
  end

  test "a formula at the release whose region is stale is rewritten: the region is part of what `already points at` means" do
    Given "dev-core.rb pointed at the release by an earlier deploy, its region since edited by hand"
    clone = typed_mock(Dev::Deps::TapClone)
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""))
    formula = formula_file("dev-core", pointed_at(OPTED_IN_FORMULA, core).sub(HAND_WRITTEN_REGION, "    # by hand\n"))

    When
    receipt = publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    receipt.summary == "d3mlabs/d3mlabs@#{TAP_HEAD[0, 12]}: dev-core → v0.8.0"
    formula.path.read == pointed_at(OPTED_IN_FORMULA, core).sub(HAND_WRITTEN_REGION, RENDERED_REGION)
  end

  test "a formula already at the release with its region current is left alone: nothing is committed" do
    Given "dev-core.rb pointed at the release, its region as dev renders it"
    clone = typed_mock(Dev::Deps::TapClone)
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""))
    current = pointed_at(OPTED_IN_FORMULA, core).sub(HAND_WRITTEN_REGION, RENDERED_REGION)
    formula = formula_file("dev-core", current)

    When
    receipt = publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    0 * clone.commit!
    0 * clone.push!
    receipt.summary == "d3mlabs/d3mlabs already points at v0.8.0: dev-core"
    formula.path.read == current
  end

  test "a formula without the markers is rewritten as before: its `def install` is the author's, and the archive is not opened" do
    Given
    clone = typed_mock(Dev::Deps::TapClone)
    formula = formula_file("dev-core", DEV_CORE_FORMULA)
    core = release_shipment("dev-core")

    When
    publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    formula.path.read == pointed_at(DEV_CORE_FORMULA, core)
    !(@scratch / "archives").exist?
  end

  test "over a real tap, a formula already at the release is left alone: a second deploy commits nothing and says so" do
    Given "the tap on its origin, a first deploy done"
    tap = real_tap
    real_publisher(forge, taps: [tap]).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    published = origin_git.capture(["rev-parse", "main"]).strip

    When
    receipt = real_publisher(forge, taps: [tap]).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt == Dev::Lifecycle::Receipt.new(
      summary: "d3mlabs/d3mlabs already points at v0.8.0: dev-core, dev",
      hint: "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev",
    )
    origin_git.capture(["rev-parse", "main"]).strip == published
  end

  test "two formulas with no depends_on between them are both in the upgrade line: brew upgrades neither for the other" do
    Given "a tap whose dev.rb does not depend on dev-core"
    clone = typed_mock(Dev::Deps::TapClone)
    core_formula = formula_file("dev-core", DEV_CORE_FORMULA)
    dev_formula = formula_file("dev", DEV_FORMULA.sub("  depends_on \"d3mlabs/d3mlabs/dev-core\"\n", ""))

    When
    receipt = publisher(forge, clone).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-core") >> core_formula
    1 * clone.formula("dev") >> dev_formula
    1 * clone.commit!(message: "dev-core, dev: 0.8.0", files: [core_formula, dev_formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    receipt.hint == "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev-core d3mlabs/d3mlabs/dev"
  end

  test "only the formulas that moved are committed: one already at the release, the other not" do
    Given "dev-core already published, dev not"
    clone = typed_mock(Dev::Deps::TapClone)
    core = release_shipment("dev-core")
    core_formula = formula_file("dev-core", pointed_at(DEV_CORE_FORMULA, core))
    dev_formula = formula_file("dev", DEV_FORMULA)

    When
    receipt = publisher(forge, clone).publish([core, release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-core") >> core_formula
    1 * clone.formula("dev") >> dev_formula
    1 * clone.commit!(message: "dev: 0.8.0", files: [dev_formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    receipt.summary == "d3mlabs/d3mlabs@#{TAP_HEAD[0, 12]}: dev → v0.8.0"
  end

  test "the clone is asked for under brew's own layout in the scratch and synced before any formula is written: a build the release has no asset for ends the run there" do
    Given "a build the release has no asset for"
    clone = typed_mock(Dev::Deps::TapClone)
    made = []
    @targets << Dev::Lifecycle::TargetDeclaration.new(name: "dev-extra", desc: "No asset")
    extra = formula_file("dev-extra")

    When
    publisher(forge(lookups: 1), clone, made:).publish([release_shipment("dev-extra")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    raises(Dev::Lifecycle::GithubReleases::AssetMissingError)
    made == [[@tap, @scratch / "d3mlabs" / "homebrew-d3mlabs"]]
    1 * clone.sync!
    1 * clone.formula("dev-extra") >> extra
    0 * clone.commit!
    0 * clone.push!
    !extra.exist?
  end

  test "a formula whose deps and resources regions opt in gets them rendered from the release entry: what the build installs, as depends_on edges and vendored gems (dev#917)" do
    Given "dev-core.rb with the three regions, and a release entry recording dev's runtime"
    clone = typed_mock(Dev::Deps::TapClone)
    formula = formula_file("dev-core", <<~RUBY)
      class DevCore < Formula
        desc "Find repo with dev.yml and run declared commands"
        url "#{SOURCE_TARBALL}"
        sha256 "#{OLD_SHA}"

        # dev:deps
        # dev:end

        # dev:resources
        # dev:end

        def install
          # dev:install
          # dev:end
        end
      end
    RUBY
    deps = [
      export(:brew, "gh"),
      export(:brew, "colima", metadata: { "environments" => { "host" => ["darwin"] } }),
      export(:bundler, "cli-ui", version: "2.7.0", digest: "SHA256=#{RESOURCE_SHA}"),
    ]
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""), deps:)

    When "a deploy, then a second"
    publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    text = formula.path.read
    receipt = publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "each region at its markers' indent; the install vendors the gems into libexec; the second deploy finds every region current and commits nothing"
    2 * clone.sync!
    2 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    text.include?(<<~RUBY.gsub(/^(?!$)/, "  "))
      # dev:deps
      # rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten
      depends_on "gh"

      on_macos do
        depends_on "colima"
      end
      # dev:end

      # dev:resources
      # rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten
      resource "cli-ui" do
        url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"
        sha256 "#{RESOURCE_SHA}"
      end
      # dev:end
    RUBY
    text.include?(<<~RUBY.gsub(/^/, "    "))
      (libexec/"dev-core").install Dir["*"]
      ENV["GEM_HOME"] = libexec
      ENV["GEM_PATH"] = libexec
      resources.each { |r| system "gem", "install", r.cached_download, "--no-document", "--ignore-dependencies", "--install-dir", libexec }
      bin.install_symlink libexec/"dev-core/bin/dev"
    RUBY
    receipt.summary == "d3mlabs/d3mlabs already points at v0.8.0: dev-core"
  end

  test "a build the tap has no formula for gets one authored whole: class, desc from the target, homepage, the stable spec and the three regions — and the next deploy rewrites its regions (dev#917)" do
    Given "a third target the tap has no formula for, with a runtime"
    clone = typed_mock(Dev::Deps::TapClone)
    @targets << Dev::Lifecycle::TargetDeclaration.new(name: "dev-extra", desc: "The extra tool")
    formula = formula_file("dev-extra")
    gh = forge(lookups: 0).answers(["release", "view", "v0.8.0"], with: [{ "name" => "dev-extra-0.8.0.zip", "url" => "#{DOWNLOADS}/dev-extra-0.8.0.zip" }])
    extra = release_shipment("dev-extra", bytes: zip_bytes("bin/extra" => "#!/bin/sh"), deps: [export(:brew, "jq")])

    When
    receipt = publisher(gh, clone).publish([extra], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    1 * clone.sync!
    1 * clone.formula("dev-extra") >> formula
    1 * clone.commit!(message: "dev-extra: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    receipt.summary == "d3mlabs/d3mlabs@#{TAP_HEAD[0, 12]}: dev-extra → v0.8.0"
    receipt.hint == "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev-extra"
    formula.path.read == <<~RUBY
      # dev-extra: authored by `dev deploy brew` from the dev-extra release. The regions
      # between a `# dev:…` marker and its `# dev:end` are rewritten on every deploy
      # that moves this formula; what is outside them is yours to edit.
      class DevExtra < Formula
        desc "The extra tool"
        homepage "https://github.com/d3mlabs/dev"
        url "#{DOWNLOADS}/dev-extra-0.8.0.zip"
        sha256 "#{extra.archive_sha256}"

        # dev:deps
        # rendered by `dev deploy brew` from the dev-extra release entry — hand edits are overwritten
        depends_on "jq"
        # dev:end

        # dev:resources
        # rendered by `dev deploy brew` from the dev-extra release entry — hand edits are overwritten
        # dev:end

        def install
          # dev:install
          # rendered by `dev deploy brew` from the dev-extra archive — hand edits are overwritten
          (libexec/"dev-extra").install Dir["*"]
          bin.install_symlink libexec/"dev-extra/bin/extra"
          # dev:end
        end
      end
    RUBY
  end

  test "a working artifact from the store is refused before the tap is touched: a formula points at a release asset, never at a store file" do
    Given
    made = []

    When
    publisher(forge(lookups: 0), typed_mock(Dev::Deps::TapClone), made:).publish([store_shipment("dev-core")], channel:, track: Dev::Lifecycle::Track::Testing, scratch: @scratch)

    Then
    error = raises(Dev::Deps::BrewPublisher::WorkingArtifactError)
    error.message.include?("from the store (the testing track)")
    error.message.include?("dev deploy brew --release <version>")
    made == []
  end

  test "a lock pinning from #{what} and no `tap:` option has no destination; the refusal names the option (dev#919)" do
    Given
    taps = names.map { |name| Dev::Deps::Tap.new(name:) }
    made = []

    When
    publisher(forge(lookups: 0), typed_mock(Dev::Deps::TapClone), taps:, made:).publish([release_shipment("dev-core")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    e = raises(error)
    names.all? { |name| e.message.include?(name) }
    e.message.include?("brew: { tap: owner/repo }")
    made == []

    Where
    what           | names                                | error
    "no tap"       | []                                   | Dev::Deps::BrewPublisher::NoTapError
    "several taps" | ["d3mlabs/d3mlabs", "acme/tools"]    | Dev::Deps::BrewPublisher::AmbiguousTapError
  end

  test "the channel's `tap:` option is the destination: a lock pinning from two taps publishes to the named one, with the lock's url for it (dev#919)" do
    Given "the lock pins from a local tap (a file:// url) and from another; the channel names the local tap"
    clone = typed_mock(Dev::Deps::TapClone)
    made = []
    local_tap = Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs", url: "file:///taps/homebrew-d3mlabs")
    taps = [Dev::Deps::Tap.new(name: "acme/tools"), local_tap]
    core = release_shipment("dev-core")
    formula = formula_file("dev-core", DEV_CORE_FORMULA)

    When
    receipt = publisher(forge(lookups: 1), clone, taps:, made:)
      .publish([core], channel: channel(options: { "tap" => "d3mlabs/d3mlabs" }), track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "the clone is the lock's tap, url and all, under the named tap's layout"
    made == [[local_tap, @scratch / "d3mlabs" / "homebrew-d3mlabs"]]
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    receipt.summary == "d3mlabs/d3mlabs@#{TAP_HEAD[0, 12]}: dev-core → v0.8.0"
    formula.path.read.include?(core.archive_sha256)
  end

  test "a `tap:` the lock pins nothing from is still the destination — publishing to a tap is not pinning from it (dev#919)" do
    Given "a lock with no tap pins at all; the channel names the tap"
    clone = typed_mock(Dev::Deps::TapClone)
    made = []
    core = release_shipment("dev-core")
    formula = formula_file("dev-core", DEV_CORE_FORMULA)

    When
    receipt = publisher(forge(lookups: 1), clone, taps: [], made:)
      .publish([core], channel: channel(options: { "tap" => "d3mlabs/d3mlabs" }), track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "the clone is the named tap, reached by name alone"
    made == [[Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs"), @scratch / "d3mlabs" / "homebrew-d3mlabs"]]
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    1 * clone.commit!(message: "dev-core: 0.8.0", files: [formula])
    1 * clone.push!
    1 * clone.head >> TAP_HEAD
    receipt.summary == "d3mlabs/d3mlabs@#{TAP_HEAD[0, 12]}: dev-core → v0.8.0"
  end

  test "a `tap:` option that is not an owner/repo string is refused: #{raw.inspect}" do
    Given
    made = []

    When
    publisher(forge(lookups: 0), typed_mock(Dev::Deps::TapClone), made:)
      .publish([release_shipment("dev-core")], channel: channel(options: { "tap" => raw }), track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    e = raises(Dev::Deps::BrewPublisher::InvalidTapOptionError)
    e.message.include?("brew: { tap:")
    made == []

    Where
    raw
    "d3mlabs"
    ["d3mlabs/d3mlabs"]
    ""
  end

  test "a gem the release entry holds without a checksum is refused before anything is written or committed" do
    Given
    clone = typed_mock(Dev::Deps::TapClone)
    with_resources_region = DEV_CORE_FORMULA.sub(/  resource .*?  end\n/m, "  # dev:resources\n  # dev:end\n")
    formula = formula_file("dev-core", with_resources_region)
    core = release_shipment("dev-core", deps: [export(:bundler, "cli-ui", version: "2.7.0")])

    When
    publisher(forge(lookups: 1), clone).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    raises(Dev::Deps::FormulaRender::MissingGemDigestError)
    1 * clone.sync!
    1 * clone.formula("dev-core") >> formula
    0 * clone.commit!
    0 * clone.push!
    formula.path.read == with_resources_region
  end

  test "to_s is the channel's name, as dev help renders a protocol; the head is pointed, the formula's stable spec being the pointer" do
    Given
    brew = publisher(forge(lookups: 0), typed_mock(Dev::Deps::TapClone))

    Expect
    brew.to_s == "brew"
    brew.head_strategy == Dev::Lifecycle::HeadStrategy::Pointed
    brew.takes == [Dev::Lifecycle::ArtifactKind::Archive]
  end
end

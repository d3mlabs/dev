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

# The brew publisher against a real tap (a bare origin in a temp dir, a
# clone in the channel's scratch) and a scripted forge (FakeGh answers the
# asset urls). The formulas are dev-core.rb's and dev.rb's shapes.
transform!(RSpock::AST::Transformation)
class Dev::Deps::BrewPublisherTest < Minitest::Test
  GIT = Dev::Lifecycle::Git
  TAG = Dev::Lifecycle::ReleaseTag.new("0.8.0")
  RELEASE_SHA = "3f2a1c9d8e7b4455"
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
    seed_tap
    @tap = Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs", url: "file://#{@origin}")
    @targets = [
      Dev::Lifecycle::TargetDeclaration.new(name: "dev-core", desc: "The org-blank tool"),
      Dev::Lifecycle::TargetDeclaration.new(name: "dev", desc: "The d3mlabs deployment"),
    ]
  end

  def teardown
    FileUtils.rm_rf(@workspace)
    super
  end

  # The tap on its origin, with both formulas at the source tarball.
  def seed_tap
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
  end

  # The publisher's clone, made ahead so the commit has an identity — as
  # the operator's clone would through their global git config.
  def prepare_clone
    dir = @scratch / "d3mlabs" / "homebrew-d3mlabs"
    dir.parent.mkpath
    GIT.new(root: dir.parent).capture(["clone", "-q", "file://#{@origin}", "homebrew-d3mlabs"])
    GIT.new(root: dir).capture(["config", "user.name", "t"])
    GIT.new(root: dir).capture(["config", "user.email", "t@t"])
    dir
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

  # As rendered into OPTED_IN_FORMULA, at the markers' indent.
  RENDERED_REGION = <<~RUBY.gsub(/^/, "    ").freeze
    # rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten
    (libexec/"dev-core").install Dir["*"]
    bin.install_symlink libexec/"dev-core/bin/dev"
  RUBY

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
    Dev::Lifecycle::Manifest::Release::Export.new(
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

  def publisher(gh, taps: [@tap])
    Dev::Deps::BrewPublisher.new(project_root: @project, taps:, releases: Dev::Lifecycle::GithubReleases.new(gh:))
  end

  def origin_git
    GIT.new(root: @origin)
  end

  def origin_formula(name)
    origin_git.capture(["show", "main:Formula/#{name}.rb"])
  end

  test "a release's archives point each formula of a build's name at that build's asset with release.json's digest, in one commit pushed to the tap" do
    Given "the clone in the scratch, and the forge serving both assets"
    prepare_clone
    gh = forge
    core = release_shipment("dev-core")
    deployment = release_shipment("dev")

    When
    receipt = publisher(gh).publish([core, deployment], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "both formulas moved from the shared source tarball to their own asset, the resource untouched; the receipt is the tap's commit " \
         "with the upgrade line as its hint (what bin/release.rb closed on, dev#514) — the deployment alone, since it depends on " \
         "dev-core and brew upgrades a dependency with its dependent (dev#531); the urls the forge's answers"
    origin_formula("dev-core") == DEV_CORE_FORMULA.sub(SOURCE_TARBALL, "#{DOWNLOADS}/dev-core-0.8.0.zip").sub(OLD_SHA, core.archive_sha256)
    origin_formula("dev") == DEV_FORMULA.sub(SOURCE_TARBALL, "#{DOWNLOADS}/dev-0.8.0.zip").sub(OLD_SHA, deployment.archive_sha256)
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
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(OPTED_IN_FORMULA)
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: opt in"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "bin/dev-helper" => "#!/bin/sh", "lib/dev.rb" => "", "VERSION" => "0.8.0"))

    When
    receipt = publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "the stable spec moved and the region holds the render; the symlink line names both executables, sorted"
    origin_formula("dev-core") == OPTED_IN_FORMULA
      .sub(SOURCE_TARBALL, "#{DOWNLOADS}/dev-core-0.8.0.zip").sub(OLD_SHA, core.archive_sha256)
      .sub("    (libexec/\"dev\").install \"bin\", \"lib\"\n", RENDERED_REGION.sub("bin/dev\"\n", "bin/dev\", libexec/\"dev-core/bin/dev-helper\"\n"))
    receipt.summary.end_with?(": dev-core → v0.8.0")
    # The archive was read in the channel's scratch, beside the tap's clone.
    (@scratch / "archives" / "dev-core-0.8.0" / "bin" / "dev").file?
  end

  # What dev-core carries for the xcode integration: the xcodes pin, whole.
  XCODES_CARRIED = Dev::Lifecycle::Manifest::Release::CarriedExports.new({
    xcode: [
      Dev::Lifecycle::Manifest::Release::Export.new(
        address: Dev::Deps::PackageAddress.new(integration: :brew, name: "xcodes", coordinate: Dev::Deps::TapName.new(name: "xcodesorg/made")),
        version: "1.6.2", targets: [], source: "xcodesorg/made@def456",
        metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] } },
      ),
    ],
  })

  test "a shipment carrying pins for the integrations gets them written beside the installed tree as the sidecar, the install region's one heredoc — what the installed dev builds its needs table from (dev#916)" do
    Given "dev-core.rb opted in, and dev-core's archive carrying the xcode integration's tooling"
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(OPTED_IN_FORMULA)
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: opt in"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""), carries: XCODES_CARRIED)

    When
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    formula = origin_formula("dev-core")

    Then "the sidecar is written after the tree, at the tree's root, as CarriedExports renders it; the symlinks follow"
    formula.include?(<<~RUBY.gsub(/^/, "    "))
      (libexec/"dev-core").install Dir["*"]
      (libexec/"dev-core/carried-exports.json").write <<~'JSON'
      #{XCODES_CARRIED.render.chomp.gsub(/^/, "  ")}
      JSON
      bin.install_symlink libexec/"dev-core/bin/dev"
    RUBY
    formula.include?('"tap": "xcodesorg/made"')
    # Ruby reads the heredoc back as the document: the sidecar reads whole.
    Dev::Lifecycle::Manifest::Release::CarriedExports.from_json_hash(
      JSON.parse(formula[/<<~'JSON'\n(.*?)\n\s*JSON\n/m, 1]),
    ) == XCODES_CARRIED
  end

  test "an archive with no bin/ renders the tree line alone" do
    Given
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(OPTED_IN_FORMULA)
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: opt in"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    core = release_shipment("dev-core", bytes: zip_bytes("lib/dev.rb" => "", "VERSION" => "0.8.0"))

    When
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    Dev::Deps::FormulaFile.new(path: @scratch / "d3mlabs" / "homebrew-d3mlabs" / "Formula" / "dev-core.rb").region(Dev::Deps::FormulaFile::Region::Install) == [
      "# rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten",
      '(libexec/"dev-core").install Dir["*"]',
    ]
  end

  test "a formula at the release whose region is stale is rewritten: the region is part of what `already points at` means" do
    Given "a first deploy rendered the region, then a hand edit"
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(OPTED_IN_FORMULA)
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: opt in"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""))
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    Dev::Deps::FormulaFile.new(path: dir / "Formula" / "dev-core.rb").write_region(Dev::Deps::FormulaFile::Region::Install, ["# by hand"])
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: by hand"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])

    When
    receipt = publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt.summary.end_with?(": dev-core → v0.8.0")
    origin_formula("dev-core").include?(RENDERED_REGION)
    origin_git.capture(["log", "--format=%s", "main"]).lines.first.strip == "dev-core: 0.8.0"
  end

  test "a formula already at the release with its region current is left alone: a second deploy commits nothing" do
    Given
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(OPTED_IN_FORMULA)
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: opt in"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""))
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    published = origin_git.capture(["rev-parse", "main"]).strip

    When
    receipt = publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt.summary == "d3mlabs/d3mlabs already points at v0.8.0: dev-core"
    origin_git.capture(["rev-parse", "main"]).strip == published
  end

  test "a formula without the markers is rewritten as before: its `def install` is the author's, and the archive is not opened" do
    Given
    prepare_clone
    core = release_shipment("dev-core")

    When
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    origin_formula("dev-core") == DEV_CORE_FORMULA.sub(SOURCE_TARBALL, "#{DOWNLOADS}/dev-core-0.8.0.zip").sub(OLD_SHA, core.archive_sha256)
    !(@scratch / "archives").exist?
  end

  test "a formula already at the release is left alone: a second deploy commits nothing and says so" do
    Given "a first deploy done"
    prepare_clone
    publisher(forge).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    published = origin_git.capture(["rev-parse", "main"]).strip

    When
    receipt = publisher(forge).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt == Dev::Lifecycle::Receipt.new(
      summary: "d3mlabs/d3mlabs already points at v0.8.0: dev-core, dev",
      hint: "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev",
    )
    origin_git.capture(["rev-parse", "main"]).strip == published
  end

  test "two formulas with no depends_on between them are both in the upgrade line: brew upgrades neither for the other" do
    Given "a tap whose dev.rb does not depend on dev-core"
    dir = prepare_clone
    (dir / "Formula" / "dev.rb").write(DEV_FORMULA.sub("  depends_on \"d3mlabs/d3mlabs/dev-core\"\n", ""))
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev: no edge"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])

    When
    receipt = publisher(forge).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt.hint == "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev-core d3mlabs/d3mlabs/dev"
  end

  test "only the formulas that moved are committed: one already at the release, the other not" do
    Given "dev-core already published, dev not"
    prepare_clone
    publisher(forge(lookups: 1)).publish([release_shipment("dev-core")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    When
    receipt = publisher(forge).publish([release_shipment("dev-core"), release_shipment("dev")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt.summary.end_with?(": dev → v0.8.0")
    origin_git.capture(["log", "-1", "--format=%s", "main"]).strip == "dev: 0.8.0"
  end

  test "the clone is made in the scratch when absent, under brew's own layout, before any formula is read" do
    Given "no clone yet, and a build the release has no asset for — so the run ends right after the clone"
    @targets << Dev::Lifecycle::TargetDeclaration.new(name: "dev-extra", desc: "No asset")

    When
    publisher(forge(lookups: 1)).publish([release_shipment("dev-extra")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    raises(Dev::Lifecycle::GithubReleases::AssetMissingError)
    (@scratch / "d3mlabs" / "homebrew-d3mlabs" / ".git").directory?
    (@scratch / "d3mlabs" / "homebrew-d3mlabs" / "Formula" / "dev.rb").file?
  end

  test "a formula whose deps and resources regions opt in gets them rendered from the release entry: what the build installs, as depends_on edges and vendored gems (dev#917)" do
    Given "dev-core.rb with the three regions, and a release entry recording dev's runtime"
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(<<~RUBY)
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
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: regions"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    deps = [
      export(:brew, "gh"),
      export(:brew, "colima", metadata: { "environments" => { "host" => ["darwin"] } }),
      export(:bundler, "cli-ui", version: "2.7.0", digest: "SHA256=#{RESOURCE_SHA}"),
    ]
    core = release_shipment("dev-core", bytes: zip_bytes("bin/dev" => "#!/bin/sh", "lib/dev.rb" => ""), deps:)

    When "a deploy, then a second"
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    formula = origin_formula("dev-core")
    receipt = publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then "each region at its markers' indent; the install vendors the gems into libexec; the second deploy finds every region current"
    formula.include?(<<~RUBY.gsub(/^(?!$)/, "  "))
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
    formula.include?(<<~RUBY.gsub(/^/, "    "))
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
    prepare_clone
    @targets << Dev::Lifecycle::TargetDeclaration.new(name: "dev-extra", desc: "The extra tool")
    gh = forge(lookups: 0).answers(["release", "view", "v0.8.0"], with: [{ "name" => "dev-extra-0.8.0.zip", "url" => "#{DOWNLOADS}/dev-extra-0.8.0.zip" }])
    extra = release_shipment("dev-extra", bytes: zip_bytes("bin/extra" => "#!/bin/sh"), deps: [export(:brew, "jq")])

    When
    receipt = publisher(gh).publish([extra], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)
    formula = origin_formula("dev-extra")

    Then
    receipt.summary.end_with?(": dev-extra → v0.8.0")
    receipt.hint == "To update locally: brew update && brew upgrade d3mlabs/d3mlabs/dev-extra"
    formula == <<~RUBY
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
    origin_git.capture(["log", "-1", "--format=%s", "main"]).strip == "dev-extra: 0.8.0"
  end

  test "a working artifact from the store is refused: a formula points at a release asset, never at a store file" do
    Given
    prepare_clone

    When
    publisher(forge(lookups: 0)).publish([store_shipment("dev-core")], channel:, track: Dev::Lifecycle::Track::Testing, scratch: @scratch)

    Then
    error = raises(Dev::Deps::BrewPublisher::WorkingArtifactError)
    error.message.include?("from the store (the testing track)")
    error.message.include?("dev deploy brew --release <version>")
    origin_git.capture(["log", "--format=%s", "main"]).lines.length == 1
  end

  test "a lock pinning from #{what} and no `tap:` option has no destination; the refusal names the option (dev#919)" do
    Given
    taps = names.map { |name| Dev::Deps::Tap.new(name:) }

    When
    publisher(forge(lookups: 0), taps:).publish([release_shipment("dev-core")], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    e = raises(error)
    names.all? { |name| e.message.include?(name) }
    e.message.include?("brew: { tap: owner/repo }")

    Where
    what           | names                                | error
    "no tap"       | []                                   | Dev::Deps::BrewPublisher::NoTapError
    "several taps" | ["d3mlabs/d3mlabs", "acme/tools"]    | Dev::Deps::BrewPublisher::AmbiguousTapError
  end

  test "the channel's `tap:` option is the destination: a lock pinning from two taps publishes to the named one, with the lock's url for it (dev#919)" do
    Given "the lock pins from the test tap (a file:// url) and from another; the channel names the test tap"
    prepare_clone
    taps = [Dev::Deps::Tap.new(name: "acme/tools"), @tap]
    core = release_shipment("dev-core")

    When
    receipt = publisher(forge(lookups: 1), taps:).publish([core], channel: channel(options: { "tap" => "d3mlabs/d3mlabs" }), track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt.summary.end_with?(": dev-core → v0.8.0")
    origin_formula("dev-core").include?(core.archive_sha256)
  end

  test "a `tap:` the lock pins nothing from is still the destination — publishing to a tap is not pinning from it (dev#919)" do
    Given "a lock with no tap pins at all; the channel names the test tap by name, whose clone is already in the scratch"
    prepare_clone
    core = release_shipment("dev-core")

    When
    receipt = publisher(forge(lookups: 1), taps: []).publish([core], channel: channel(options: { "tap" => "d3mlabs/d3mlabs" }), track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    receipt.summary.end_with?(": dev-core → v0.8.0")
  end

  test "a `tap:` option that is not an owner/repo string is refused: #{raw.inspect}" do
    When
    publisher(forge(lookups: 0)).publish([release_shipment("dev-core")], channel: channel(options: { "tap" => raw }), track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    e = raises(Dev::Deps::BrewPublisher::InvalidTapOptionError)
    e.message.include?("brew: { tap:")

    Where
    raw
    "d3mlabs"
    ["d3mlabs/d3mlabs"]
    ""
  end

  test "a gem the release entry holds without a checksum is refused before anything is committed" do
    Given
    dir = prepare_clone
    (dir / "Formula" / "dev-core.rb").write(DEV_CORE_FORMULA.sub(/  resource .*?  end\n/m, "  # dev:resources\n  # dev:end\n"))
    GIT.new(root: dir).capture(["commit", "-q", "-am", "dev-core: resources region"])
    GIT.new(root: dir).capture(["push", "-q", "origin", "main"])
    core = release_shipment("dev-core", deps: [export(:bundler, "cli-ui", version: "2.7.0")])

    When
    publisher(forge(lookups: 1)).publish([core], channel:, track: Dev::Lifecycle::Track::Live, scratch: @scratch)

    Then
    raises(Dev::Deps::FormulaRender::MissingGemDigestError)
    origin_git.capture(["log", "-1", "--format=%s", "main"]).strip == "dev-core: resources region"
  end

  test "to_s is the channel's name, as dev help renders a protocol; the head is pointed, the formula's stable spec being the pointer" do
    Expect
    publisher(forge(lookups: 0)).to_s == "brew"
    publisher(forge(lookups: 0)).head_strategy == Dev::Lifecycle::HeadStrategy::Pointed
    publisher(forge(lookups: 0)).takes == [Dev::Lifecycle::ArtifactKind::Archive]
  end
end

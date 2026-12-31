# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/cli/target_declaration_parser"
require "dev/deps/brew_repository"
require "dev/deps/bundler_repository"
require "dev/deps/formula_render"
require "dev/deps/gh_repository"
require "dev/deps/lockfile_store"
require "dev/lifecycle"
require "fileutils"
require "open3"
require "pathname"
require "tmpdir"
require "yaml"

# dev's own two shipping targets (dev.yml `targets:`, dev#429, dev#675)
# ship what the d3mlabs tap's two formulas install from — so their file
# sets are a contract, pinned here by running the real ports over this
# checkout: the identity builder stages the tracked files, each target's
# `files:` selection is archived, and the archive is listed. The
# deployment's set carries a keg payload (README, LICENSE) on purpose: its
# two etc files land outside the keg, and brew refuses an empty one
# (dev#517). The two integration targets ship nothing: each owns and
# exports the group of dev's manifest that pins its integration's tooling
# (dev#911), and dev-core carries them (dev#916): its install writes the
# pins beside the tree, where the installed dev reads its needs from.
transform!(RSpock::AST::Transformation)
class Dev::OwnTargetsTest < Minitest::Test
  DEV_ROOT = Pathname(File.expand_path("../..", __dir__))

  def setup
    @root = Pathname(Dir.mktmpdir("dev-own-targets-"))
    @targets = Dev::Cli::TargetDeclarationParser.new.parse_all(YAML.safe_load_file(DEV_ROOT / "dev.yml").fetch("targets"))
    @ports = Dev::Lifecycle::Ports.new(project_root: DEV_ROOT)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # Build and package one of dev's targets into the temp store.
  #
  # @param name [String]
  # @return [Array<String>] the zip's entries, sorted
  def archive_entries(name)
    declaration = @targets.fetch(name)
    target = T.must(declaration.targets.first)
    install = @root / name / "install"
    @ports.builder_for(declaration).build(target, install)
    packed = @ports.packager_for(declaration).package(target, install, @root / name / "store" / name)
    Open3.capture2("unzip", "-Z1", packed.archive.to_s).first.lines.map(&:chomp).sort
  end

  test "no target declares a builder: — the checkout is the stage; the two shipping targets' files: select what ships, the integration targets ship nothing and export their tooling, which dev-core carries" do
    Given
    shipping = @targets.values_at("dev-core", "dev")
    tooling = @targets.values_at("xcode-integration", "wwise-integration")
    # The fleet integration shells to gh alone, which `runtime` pins: a
    # target of the integrations' shape owning no group yet (dev#1084).
    fleet = @targets.fetch("fleet-integration")

    Expect
    @targets.keys == ["dev-core", "dev", "xcode-integration", "wwise-integration", "fleet-integration"]
    @targets.values.none?(&:buildable?)
    shipping.all? { |target| target.packager.is_a?(Dev::Lifecycle::PackagerSpec::Archive) }
    shipping.none? { |target| target.packager.files.whole? }
    tooling.all? { |target| target.packager == Dev::Lifecycle::PackagerSpec::None.new }
    tooling.map { |target| target.edges_for(nil).deps } == [[:xcode], [:wwise]]
    tooling.map { |target| target.edges_for(nil).exports } == [[:xcode], [:wwise]]
    fleet.packager == Dev::Lifecycle::PackagerSpec::None.new
    fleet.edges_for(nil).deps == []
    fleet.edges_for(nil).exports == []
    @targets.fetch("dev-core").edges_for(nil).carries == ["xcode-integration", "wwise-integration", "fleet-integration"]
    @targets.fetch("dev-core").edges_for(nil).deps == [:runtime, :project]
    @targets.fetch("dev-core").edges_for(nil).depends_on == []
    (DEV_ROOT / "bin").children.map { |path| path.basename.to_s }.grep(/\Ainstall-/).empty?
  end

  test "dev-core carries the integrations' tooling as dev's own lock pins it — the xcode and wwise groups, whole — and exports none of it" do
    Given "the graph over dev's own dev.yml and lock"
    lock_store = Dev::Deps::LockfileStore.new(dir: DEV_ROOT)
    closure = Dev::Lifecycle::Closure.new(declarations: @targets.values, lock_groups: lock_store.read.integrations_by_group, kinds: Dev::Deps::Registry.kinds)
    entries = Dev::Deps::LockEntry.new
    pins = Dev::Lifecycle::ExportedPins.new(
      closure:, lock_store:, repositories: { brew: Dev::Deps::BrewRepository.new, gh: Dev::Deps::GhRepository.new }, kinds: Dev::Deps::Registry.kinds, entries:,
    )
    core = Dev::Lifecycle::Target.parse("dev-core", @targets.values)

    When
    carried = pins.carries(core)

    Then
    carried.by_group.keys == [:xcode, :wwise]
    carried.by_group.fetch(:xcode).map { |export| export.address.name } == ["xcodes"]
    carried.by_group.fetch(:wwise).map { |export| export.address.name } == ["wwise-cli"]
    carried.by_group.flat_map { |group, held| held.map { |pin| entries.carried(group:, pin:) } } == lock_store.read.pins.select { |pin| %i[xcode wwise].include?(pin.group) }
    pins.exports(core).none? { |export| %i[xcode wwise].include?(export.address.integration) }
    pins.exports(core).map { |export| export.address.name }.intersection(["xcodes", "wwise-cli"]) == []
  end

  test "dev-core installs its runtime at a destination — the lock's runtime group and the project Ruby pin, whole — which the brew publisher renders as the formula's depends_on: the core three and the tap's ruby@X.Y.Z everywhere, never core's rolling ruby (dev#938), the container engine on macOS, the archivers on Linux (dev#917), and the two gems the tool runs on as resources with their sha256s (dev#942)" do
    Given "the graph over dev's own dev.yml and lock"
    lock_store = Dev::Deps::LockfileStore.new(dir: DEV_ROOT)
    closure = Dev::Lifecycle::Closure.new(declarations: @targets.values, lock_groups: lock_store.read.integrations_by_group, kinds: Dev::Deps::Registry.kinds)
    pins = Dev::Lifecycle::ExportedPins.new(
      closure:, lock_store:,
      repositories: {
        brew: Dev::Deps::BrewRepository.new, ruby: Dev::Deps::BrewRepository.new, gh: Dev::Deps::GhRepository.new,
        bundler: Dev::Deps::BundlerRepository.new(project_root: DEV_ROOT),
      },
      kinds: Dev::Deps::Registry.kinds,
      entries: Dev::Deps::LockEntry.new,
    )
    core = Dev::Lifecycle::Target.parse("dev-core", @targets.values)

    When
    deps = pins.deps(core)
    rendered = Dev::Deps::FormulaRender.new.deps("dev-core", deps)
    resources = Dev::Deps::FormulaRender.new.resources("dev-core", deps)

    Then
    deps.map { |export| export.address.name }.sort ==
      ["cli-ui", "colima", "docker", "docker-buildx", "gh", "git", "ruby", "shadowenv", "sorbet-runtime", "unzip", "zip"]
    deps.map { |export| export.address.integration }.tally == { brew: 8, ruby: 1, bundler: 2 }
    deps.find { |export| export.address.integration == :ruby }.version == RUBY_VERSION
    deps.select { |export| export.address.integration == :bundler }.all? { |export| export.digest.to_s.start_with?("SHA256=") }
    resources.grep(/\Aresource "/) == ['resource "cli-ui" do', 'resource "sorbet-runtime" do']
    resources.grep(/\A  sha256 "\h{64}"\z/).length == 2
    rendered.drop(1) == [
      "depends_on \"d3mlabs/d3mlabs/ruby@#{RUBY_VERSION}\"",
      'depends_on "gh"',
      'depends_on "git"',
      'depends_on "shadowenv"',
      "",
      "on_macos do",
      '  depends_on "colima"',
      '  depends_on "docker"',
      '  depends_on "docker-buildx"',
      "end",
      "",
      "on_linux do",
      '  depends_on "unzip"',
      '  depends_on "zip"',
      "end",
    ]
  end

  test "dev-core ships the org-blank tool: bin/dev alone (the executables contract, dev#669), lib, share, VERSION, LICENSE, README — nothing of dev.yml, the Gemfile, the org payload, nor dev's manifest and lock, which the install's sidecar stands in for (dev#916)" do
    When
    entries = archive_entries("dev-core")

    Then
    entries.map { |entry| entry.split("/").first }.uniq.sort == %w[LICENSE README.md VERSION bin lib share]
    entries.grep(%r{\Abin/.}) == ["bin/dev"]
    entries.include?("lib/dev/lifecycle/archive.rb")
    entries.include?("VERSION")
    entries.none? { |entry| %w[dev.yml Gemfile deploy/ test/ dependencies.rb deps.lock].any? { |kept_out| entry.start_with?(kept_out) } }
  end

  test "dev ships the d3mlabs payload at its checkout paths — deploy/d3mlabs/config.yml and Brewfile — with the keg payload brew needs beside it (dev#517)" do
    When
    entries = archive_entries("dev")

    Then
    entries == %w[LICENSE README.md deploy/ deploy/d3mlabs/ deploy/d3mlabs/Brewfile deploy/d3mlabs/config.yml]
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_declaration_parser"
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
# (dev#517). The two integration targets ship nothing: each owns the group
# of dev's manifest that pins its integration's tooling (dev#911).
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

  test "no target declares a builder: — the checkout is the stage; the two shipping targets' files: select what ships, the integration targets ship nothing" do
    Given
    shipping = @targets.values_at("dev-core", "dev")
    tooling = @targets.values_at("xcode-integration", "wwise-integration")

    Expect
    @targets.keys == ["dev-core", "dev", "xcode-integration", "wwise-integration"]
    @targets.values.none?(&:buildable?)
    shipping.all? { |target| target.packager.is_a?(Dev::Lifecycle::PackagerSpec::Archive) }
    shipping.none? { |target| target.packager.files.whole? }
    tooling.all? { |target| target.packager == Dev::Lifecycle::PackagerSpec::None.new }
    tooling.map { |target| target.edges_for(nil).deps } == [[:xcode], [:wwise]]
    (DEV_ROOT / "bin").children.map { |path| path.basename.to_s }.grep(/\Ainstall-/).empty?
  end

  test "dev-core ships the org-blank tool: bin/dev alone (the executables contract, dev#669), lib, share, VERSION, LICENSE, README, and dev's own manifest and lock as data — nothing of dev.yml, the Gemfile or the org payload" do
    When
    entries = archive_entries("dev-core")

    Then
    entries.map { |entry| entry.split("/").first }.uniq.sort == %w[LICENSE README.md VERSION bin dependencies.rb deps.lock lib share]
    entries.grep(%r{\Abin/.}) == ["bin/dev"]
    entries.include?("lib/dev/lifecycle/archive.rb")
    entries.include?("VERSION")
    entries.none? { |entry| %w[dev.yml Gemfile deploy/ test/].any? { |kept_out| entry.start_with?(kept_out) } }
  end

  test "dev ships the d3mlabs payload at its checkout paths — deploy/d3mlabs/config.yml and Brewfile — with the keg payload brew needs beside it (dev#517)" do
    When
    entries = archive_entries("dev")

    Then
    entries == %w[LICENSE README.md deploy/ deploy/d3mlabs/ deploy/d3mlabs/Brewfile deploy/d3mlabs/config.yml]
  end
end

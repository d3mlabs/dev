# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/deps/demand"
require "dev/deps/dependency"
require "dev/deps/package_id"
require "dev/environment_image"
require "dev/lifecycle"
require "dev/cli/placement"
require "dev/cli/target_demand"
require "dev/cli/target_placement"

transform!(RSpock::AST::Transformation)
class Dev::Cli::TargetDemandTest < Minitest::Test
  DEMAND = Dev::Deps::Demand
  ID = Dev::Deps::PackageId
  DECLARATION = Dev::Lifecycle::TargetDeclaration
  PLATFORM = Dev::Lifecycle::Platform
  BUILDER = Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
  RUN = Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/test.sh")
  NONE = Dev::Lifecycle::PackagerSpec::None.new
  IMAGE_PIN = ID.new(integration: :image, name: "snappy-linux")

  # snappy: the editor builds on linux64 in the image and on macos on the
  # host; the tests build on the linux64 editor; format names its own group.
  def declarations
    [
      DECLARATION.new(name: "snappy-editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos], builder: BUILDER, launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-tests", depends_on: ["snappy-editor-linux64"], deps: [:test], launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-format", deps: [:style], launcher: RUN, packager: NONE),
    ]
  end

  def closure(declarations)
    Dev::Lifecycle::Closure.new(declarations:, lock_groups: { project: [], build: [], test: [], style: [] }, kinds: Dev::Deps::Registry.kinds)
  end

  def placements(declarations)
    editor, tests, format = declarations
    {
      "snappy-editor" => Dev::Cli::TargetPlacement.new(
        declaration: editor,
        placements: { PLATFORM::Linux64 => image_placement, PLATFORM::Macos => Dev::Cli::Placement::Host.new },
        host_platform: PLATFORM::Macos,
      ),
      "snappy-tests" => Dev::Cli::TargetPlacement.new(declaration: tests, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos),
      "snappy-format" => Dev::Cli::TargetPlacement.new(declaration: format, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos),
    }
  end

  def demand(declarations = self.declarations)
    Dev::Cli::TargetDemand.new(declarations:, closure: closure(declarations), placements: placements(declarations))
  end

  def target(name, declarations = self.declarations)
    Dev::Lifecycle::Target.parse(name, declarations)
  end

  test "demand_of: the closure's groups at the platform the build is for, plus the image pin when the build is placed in one — never for a host build" do
    Expect
    demand.demand_of(target("snappy-editor-linux64")) ==
      DEMAND.new(groups: { build: [PLATFORM::Linux64], project: [PLATFORM::Linux64] }, pins: [IMAGE_PIN])
    demand.demand_of(target("snappy-editor-macos")) == DEMAND.new(groups: { build: [PLATFORM::Macos], project: [PLATFORM::Macos] })
    demand.demand_of(target("snappy-format")) == DEMAND.new(groups: { style: [] })
  end

  test "demand_of: the groups reached along an edge are the edge's target's, so they are fetched for its platform; a platform-less target's own carry none (dev#839, dev#878)" do
    Expect
    demand.demand_of(target("snappy-tests")) == DEMAND.new(groups: { test: [], build: [PLATFORM::Linux64], project: [PLATFORM::Linux64] })
  end

  test "demand_of: a cross edge fetches the dependency's groups at the dependency's platform — the exporter's — beside the build's own at its (dev#878)" do
    Given "the win64 app running the linux64 pak tool, which exports its runtime group"
    pak_tool = DECLARATION.new(name: "pak-tool", platforms: [PLATFORM::Linux64], builder: BUILDER, exports: [:project, :pak])
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64], builder: BUILDER, depends_on: ["pak-tool-linux64"])
    declarations = [pak_tool, app]
    closure = Dev::Lifecycle::Closure.new(declarations:, lock_groups: { project: [], build: [], pak: [] }, kinds: Dev::Deps::Registry.kinds)
    placements = declarations.to_h do |declaration|
      [declaration.name, Dev::Cli::TargetPlacement.new(
        declaration:, placements: declaration.platforms.to_h { |platform| [platform, image_placement] }, host_platform: PLATFORM::Linux64,
      )]
    end
    demand = Dev::Cli::TargetDemand.new(declarations:, closure:, placements:)

    Expect
    demand.demand_of(target("app-win64", declarations)) == DEMAND.new(
      groups: { build: [PLATFORM::Win64, PLATFORM::Linux64], project: [PLATFORM::Win64, PLATFORM::Linux64], pak: [PLATFORM::Linux64] },
      pins: [IMAGE_PIN],
    )
  end

  test "demand_for: the union over every target each word admits — a declaration's name admits all its builds" do
    Expect
    demand.demand_for(["snappy-editor"]) ==
      DEMAND.new(groups: { build: [PLATFORM::Linux64, PLATFORM::Macos], project: [PLATFORM::Linux64, PLATFORM::Macos] }, pins: [IMAGE_PIN])
    demand.demand_for(["snappy-tests", "snappy-format"]) ==
      DEMAND.new(groups: { test: [], build: [PLATFORM::Linux64], project: [PLATFORM::Linux64], style: [] })
  end

  test "demand_for with no word: nothing demanded of the groups — the ask is the whole lock — and every declared target's platforms, whatever the graph (dev#839)" do
    Expect
    demand.demand_for([]) == DEMAND.new(platforms: [PLATFORM::Linux64, PLATFORM::Macos])
    Dev::Cli::TargetDemand.new(declarations:, closure: nil, placements: {}).demand_for([]) ==
      DEMAND.new(platforms: [PLATFORM::Linux64, PLATFORM::Macos])
    Dev::Cli::TargetDemand::NONE.demand_for([]) == DEMAND::NONE
  end

  test "edges: the targets built first, directly" do
    Expect
    demand.edges(target("snappy-tests")) == [target("snappy-editor-linux64")]
    demand.edges(target("snappy-format")) == []
  end

  test "a word naming no target is refused by the pattern grammar" do
    When
    demand.demand_for(["snappy-edtor"])

    Then
    raises(Dev::Lifecycle::TargetPattern::UnknownTargetError)
  end

  test "--target on a project declaring no targets is refused naming the word" do
    Given
    demand = Dev::Cli::TargetDemand.new(declarations: [], closure: nil, placements: {})

    When
    demand.demand_for(["snappy-tests"])

    Then
    error = raises(Dev::Cli::TargetDemand::NoTargetsError)
    error.message.include?("--target snappy-tests: this project declares no `targets:`")
  end

  test "a target named while the graph is unbound (the lock was unreadable) is refused naming `dev deps update`" do
    Given
    demand = Dev::Cli::TargetDemand.new(declarations:, closure: nil, placements: {})

    When
    demand.demand_for(["snappy-tests"])

    Then
    error = raises(Dev::Cli::TargetDemand::UnresolvedGraphError)
    error.message.include?("`dev deps update`")
  end

  private

  def image_placement
    Dev::Cli::Placement::Image.new(image: Dev::EnvironmentImage.from_pin(image_pin))
  end

  def image_pin
    Dev::Deps::Dependency.new(
      name: "snappy-linux", integration: :image, group: :project, version: "1", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
        "registry" => "ghcr.io/d3mlabs", "apt" => [],
      },
    )
  end
end

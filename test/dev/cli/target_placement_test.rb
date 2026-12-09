# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency"
require "dev/environment_image"
require "dev/lifecycle"
require "dev/cli/placement"
require "dev/cli/target_placement"
require "support/lifecycle_fixtures"

transform!(RSpock::AST::Transformation)
class Dev::Cli::TargetPlacementTest < Minitest::Test
  include LifecycleFixtures

  test "placement_for answers a build with its platform's placement; config never enters" do
    Given "the client: win64 in the Linux image, linux64 on the host"
    placement = Dev::Cli::TargetPlacement.new(
      declaration: client_declaration,
      placements: { PLATFORM::Win64 => image_placement, PLATFORM::Linux64 => Dev::Cli::Placement::Host.new },
      host_platform: PLATFORM::Linux64,
    )

    Expect
    placement.placement_for(target("cellbound-3d-win64-dev")) == image_placement
    placement.placement_for(target("cellbound-3d-win64-release")) == image_placement
    placement.placement_for(target("cellbound-3d-linux64-dev")) == Dev::Cli::Placement::Host.new
  end

  test "a platform-less target's one build is placed under nil and is always buildable here" do
    Given
    placement = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos)

    Expect
    placement.placement_for(target("rspock")) == Dev::Cli::Placement::Host.new
    placement.buildable_here?(target("rspock"))
  end

  test "a build of another target is refused" do
    Given
    placement = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos)

    When
    placement.placement_for(target("cellbound-3d-server-linux64-dev"))

    Then
    error = raises(Dev::Cli::TargetPlacement::ForeignTargetError)
    error.message.include?("is of 'cellbound-3d-server', not 'rspock'")
  end

  test "buildable here: in an image always, on the host only when the host is the build's platform — host #{host}" do
    Given
    placement = Dev::Cli::TargetPlacement.new(
      declaration: client_declaration,
      placements: { PLATFORM::Win64 => Dev::Cli::Placement::Host.new, PLATFORM::Linux64 => image_placement },
      host_platform: host,
    )

    Expect
    placement.buildable_here?(target("cellbound-3d-win64-dev")) == win64_on_host
    placement.buildable_here?(target("cellbound-3d-linux64-dev"))

    Where
    host             | win64_on_host
    PLATFORM::Win64  | true
    PLATFORM::Macos  | false
  end

  test "executes?: a platform-less build always; on the host when the host is the build's platform; in an image when the image's OS is — host #{host} (dev#754)" do
    Given "the client: win64 on the host, linux64 in the Linux image (which also cross-produces win64)"
    placement = Dev::Cli::TargetPlacement.new(
      declaration: client_declaration,
      placements: { PLATFORM::Win64 => Dev::Cli::Placement::Host.new, PLATFORM::Linux64 => image_placement },
      host_platform: host,
    )
    gem = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: host)

    Expect
    placement.executes?(target("cellbound-3d-win64-dev")) == win64_on_host
    placement.executes?(target("cellbound-3d-linux64-dev"))
    gem.executes?(target("rspock"))

    Where
    host             | win64_on_host
    PLATFORM::Win64  | true
    PLATFORM::Macos  | false
  end

  test "executes? in an image differs from buildable_here?: the project cross-builds win64 in the Linux image, which cannot run it" do
    Given "the client's win64 build placed in the Linux image"
    placement = Dev::Cli::TargetPlacement.new(
      declaration: client_declaration,
      placements: { PLATFORM::Win64 => image_placement, PLATFORM::Linux64 => image_placement },
      host_platform: PLATFORM::Linux64,
    )

    Expect
    placement.buildable_here?(target("cellbound-3d-win64-dev"))
    !placement.executes?(target("cellbound-3d-win64-dev"))
  end

  test "environment_executes?: the environment a build is placed in executes a platform the same on every machine — the image's OS, or the host of the build's own platform (dev#878), host #{host}" do
    Given "the client: win64 on the host, linux64 in the Linux image"
    placement = Dev::Cli::TargetPlacement.new(
      declaration: client_declaration,
      placements: { PLATFORM::Win64 => Dev::Cli::Placement::Host.new, PLATFORM::Linux64 => image_placement },
      host_platform: host,
    )

    Expect "a win64 host build runs win64 tools and no other's, whatever this machine is; the image runs linux64 and nothing else"
    placement.environment_executes?(target("cellbound-3d-win64-dev"), PLATFORM::Win64)
    !placement.environment_executes?(target("cellbound-3d-win64-dev"), PLATFORM::Linux64)
    !placement.environment_executes?(target("cellbound-3d-win64-dev"), PLATFORM::Macos)
    placement.environment_executes?(target("cellbound-3d-linux64-dev"), PLATFORM::Linux64)
    !placement.environment_executes?(target("cellbound-3d-linux64-dev"), PLATFORM::Win64)

    Where
    host
    PLATFORM::Win64
    PLATFORM::Linux64
    PLATFORM::Macos
  end

  test "environment_executes?: a platform-less host build lands on any host, so the answer is this machine's" do
    Given
    gem = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos)

    Expect
    gem.environment_executes?(target("rspock"), PLATFORM::Macos)
    !gem.environment_executes?(target("rspock"), PLATFORM::Linux64)
  end

  test "assert_buildable_here! refuses a host-placed build of another platform, naming the fix" do
    Given "the editor's macos build, asked for on the Linux box"
    editor = Dev::Lifecycle::TargetDeclaration.new(name: "cellbound-3d-editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos])
    placement = Dev::Cli::TargetPlacement.new(
      declaration: editor,
      placements: { PLATFORM::Linux64 => image_placement, PLATFORM::Macos => Dev::Cli::Placement::Host.new },
      host_platform: PLATFORM::Linux64,
    )
    macos_build = Dev::Lifecycle::Target.new(declaration: editor, platform: PLATFORM::Macos)

    When
    placement.assert_buildable_here!(macos_build)

    Then
    error = raises(Dev::Cli::TargetPlacement::HostDoesNotProduceError)
    error.message.include?("`cellbound-3d-editor-macos` builds on the host, and this host is linux64, which does not produce macos")
    error.message.include?("build it on a macos host, or name an image whose toolchain produces macos under `environment:`")
  end

  test "target placements are values" do
    Given
    a = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos)
    b = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Macos)
    c = Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: PLATFORM::Linux64)

    Expect
    a == b
    a.hash == b.hash
    a != c
    a.placements.frozen?
  end

  private

  def image_placement
    Dev::Cli::Placement::Image.new(image: Dev::EnvironmentImage.from_pin(pin))
  end

  def pin
    Dev::Deps::Dependency.new(
      name: "cellbound-3d-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
        "registry" => "ghcr.io/d3mlabs", "apt" => [],
      },
    )
  end
end

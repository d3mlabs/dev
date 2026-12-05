# typed: false
# frozen_string_literal: true

require "dev/lifecycle"

# The targets the lifecycle tests speak in: cellbound-3d's shape (a client
# over two platforms and two configs, a longer-named sibling, a
# single-platform server) and a gem (no axes at all). Pure builders — every
# call returns fresh values, so tests share no state.
module LifecycleFixtures
  PLATFORM = Dev::Lifecycle::Platform
  CONFIG = Dev::Lifecycle::Config

  # @return [Dev::Lifecycle::TargetDeclaration] `cellbound-3d`: win64 + linux64, dev + release
  def client_declaration
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d",
      desc: "Client",
      platforms: [PLATFORM::Win64, PLATFORM::Linux64],
      configs: [CONFIG::Development, CONFIG::Release],
    )
  end

  # @return [Dev::Lifecycle::TargetDeclaration] `cellbound-3d-steamworks`: win64 only, release only
  def steamworks_declaration
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d-steamworks",
      desc: "Client with Steamworks compiled in",
      platforms: [PLATFORM::Win64],
      configs: [CONFIG::Release],
    )
  end

  # @return [Dev::Lifecycle::TargetDeclaration] `cellbound-3d-server`: linux64, dev + release
  def server_declaration
    Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d-server",
      desc: "Dedicated server",
      platforms: [PLATFORM::Linux64],
      configs: [CONFIG::Development, CONFIG::Release],
    )
  end

  # @return [Dev::Lifecycle::TargetDeclaration] `rspock`: no axes, its own single build
  def gem_declaration
    Dev::Lifecycle::TargetDeclaration.new(name: "rspock", desc: "The gem")
  end

  # @return [Array<Dev::Lifecycle::TargetDeclaration>] the four, in that order
  def all_declarations
    [client_declaration, steamworks_declaration, server_declaration, gem_declaration]
  end

  # @param name [String] a fully-qualified build name
  # @return [Dev::Lifecycle::Target]
  def target(name)
    Dev::Lifecycle::Target.parse(name, all_declarations)
  end
end

# typed: false
# frozen_string_literal: true

require "dev/deps/lockfile_store"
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
  # @param declarations [Array<Dev::Lifecycle::TargetDeclaration>] the grammar to read it in
  # @return [Dev::Lifecycle::Target]
  def target(name, declarations: all_declarations)
    Dev::Lifecycle::Target.parse(name, declarations)
  end

  # @return [Array<Dev::Lifecycle::TargetDeclaration>] the four and dev's
  #   own shape beside them: `xcode-integration`, whose group `xcode`
  #   holds the xcode integration's tooling and which exports it, and
  #   `dev-core`, which carries that target (dev#916)
  def carrying_declarations
    all_declarations + [
      Dev::Lifecycle::TargetDeclaration.new(name: "xcode-integration", desc: "The xcode integration's tooling", deps: [:xcode], exports: [:xcode]),
      Dev::Lifecycle::TargetDeclaration.new(name: "dev-core", desc: "dev", carries: ["xcode-integration"]),
    ]
  end

  # A lock pinning the xcode integration's tooling: `xcodes` from its tap,
  # in group `xcode`, held on darwin.
  XCODES_LOCK = <<~YAML
    brew:
      xcodes:
        group: xcode
        version: 1.6.2
        source: xcodesorg/made@def456
        tap: xcodesorg/made
        tap_commit: def456
        environments:
          host:
          - darwin
  YAML

  # What dev-core carries under XCODES_LOCK: the pin whole, placement kept.
  XCODES_CARRIED = Dev::Lifecycle::Manifest::Release::CarriedExports.new({
    xcode: [
      Dev::Deps::PublishedPin.new(
        address: Dev::Deps::PackageAddress.new(integration: :brew, name: "xcodes", coordinate: Dev::Deps::TapName.new(name: "xcodesorg/made")),
        version: "1.6.2", targets: [],
        source: "xcodesorg/made@def456", digest: nil,
        metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] } },
      ),
    ],
  })

  # What a release records as exported when the project's lock pins
  # nothing: the graph over +declarations+ with no lock groups, read
  # against +dir+ (which carries no deps.lock), so every archive exports
  # no pin.
  #
  # @param declarations [Array<Dev::Lifecycle::TargetDeclaration>]
  # @param dir [Pathname] the project root
  # @return [Dev::Lifecycle::ExportedPins]
  def empty_exports(declarations, dir)
    Dev::Lifecycle::ExportedPins.new(
      closure: Dev::Lifecycle::Closure.new(declarations:, lock_groups: {}, kinds: Dev::Deps::Registry.kinds),
      lock_store: Dev::Deps::LockfileStore.new(dir:),
      repositories: {},
      kinds: Dev::Deps::Registry.kinds,
      entries: Dev::Deps::LockEntry.new,
    )
  end

  # What `run` places when the project's lock pins nothing: a RuntimePeers
  # over {#empty_exports}, with no runtime and no layout, so every target
  # places no peer.
  #
  # @param declarations [Array<Dev::Lifecycle::TargetDeclaration>]
  # @param dir [Pathname] the project root
  # @return [Dev::Lifecycle::RuntimePeers]
  def empty_peers(declarations, dir)
    Dev::Lifecycle::RuntimePeers.new(
      closure: Dev::Lifecycle::Closure.new(declarations:, lock_groups: {}, kinds: Dev::Deps::Registry.kinds),
      lock_store: Dev::Deps::LockfileStore.new(dir:),
      runtimes: {},
      exports: empty_exports(declarations, dir),
      placement: Dev::Lifecycle::PeerPlacement.new(layouts: {}),
      executes: Dev::Lifecycle::Platform::Linux64,
    )
  end
end

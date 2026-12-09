# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "platform"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # Where a verb places a build's peers — the exported pins the build
    # was compiled against and is deployed beside, never bundled — when
    # nothing at the destination resolves them: a bare directory, as
    # opposed to a repository with its own installer (the mod manager
    # behind the ficsit channel, which reads the `.uplugin`'s `Plugins`
    # references and installs the peers itself).
    #
    # Two destinations are bare. A **runtime** is a game root a pin
    # materialised (`dev run`: the dedicated server a `steam` depot pin
    # installs), which executes one platform; a **stage** is a directory
    # a script publisher is handed beside a shipment's archive (`dev
    # deploy <channel>` with `run:`), laid out as the runtime the script
    # ships to would be. Sealed, so a layout picking a peer's target cases
    # over the two exhaustively: a runtime says what it executes, a stage
    # says what it sits beside.
    module PeerDestination
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!
      sealed!

      # Where the peers go: the directory a layout's relative paths are
      # resolved under.
      #
      # @return [Pathname]
      sig { abstract.returns(Pathname) }
      def root; end

      # A runtime root and the platform it executes: `<depot>/install`
      # for the Linux dedicated server. A layout picks each exported
      # pin's target for that platform.
      class Runtime
        extend T::Sig
        include PeerDestination
        include Dev::ValueEquality::Derived

        # @return [Pathname]
        sig { override.returns(Pathname) }
        attr_reader :root

        # @return [Platform] what the runtime executes
        sig { returns(Platform) }
        attr_reader :platform

        # @param root [Pathname]
        # @param platform [Platform]
        sig { params(root: Pathname, platform: Platform).void }
        def initialize(root:, platform:)
          @root = root
          @platform = platform
          freeze
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [root, platform]
        end
      end

      # A stage beside a shipment's archive, in a publisher's scratch. A
      # layout picks each exported pin's target from what the archive was
      # built for, since the peers sit beside it wherever the script ships
      # both.
      class Stage
        extend T::Sig
        include PeerDestination
        include Dev::ValueEquality::Derived

        # @return [Pathname]
        sig { override.returns(Pathname) }
        attr_reader :root

        # @return [Pathname] the shipment's archive the stage sits beside
        sig { returns(Pathname) }
        attr_reader :archive

        # @param root [Pathname]
        # @param archive [Pathname]
        sig { params(root: Pathname, archive: Pathname).void }
        def initialize(root:, archive:)
          @root = root
          @archive = archive
          freeze
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [root, archive]
        end
      end
    end
  end
end

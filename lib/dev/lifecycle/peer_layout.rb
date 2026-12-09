# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "manifest"
require_relative "peer"
require_relative "peer_destination"

module Dev
  module Lifecycle
    # The port between dev and what knows a runtime's layout: for the
    # pins one integration publishes, which of a pin's targets a
    # destination takes, where under the destination's root it lives,
    # and how its artifact is materialised there (a zip extracted, a tree
    # copied). The ficsit integration knows a ficsit mod lives at
    # `<game root>/FactoryGame/Mods/<Name>/` and that the Linux dedicated
    # server loads `SML-server-linux64`; dev knows none of it, and owns
    # the protocol around it (PeerPlacement: idempotent on the artifact's
    # hash, replaced whole).
    #
    # Contributed by the integration's registry entry, as its publisher
    # is; the lifecycle side holds the layouts by integration and asks
    # the one an exported pin belongs to. A pin of an integration that
    # contributes no layout is no peer any bare destination places — a
    # build input, or something the destination's own installer resolves.
    module PeerLayout
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!

      # The peer an exported pin stands for at a destination.
      #
      # @param export [Manifest::Release::Export] a pin of this layout's integration
      # @param destination [PeerDestination] where the peer is placed
      # @return [Peer]
      # @raise [StandardError] the layout's own refusal: the pin locks no
      #   target the destination takes, or the artifact is not this host's
      sig { abstract.params(export: Manifest::Release::Export, destination: PeerDestination).returns(Peer) }
      def peer_of(export, destination); end

      # Materialise the peer's artifact into its directory, which exists
      # and is empty.
      #
      # @param peer [Peer] one this layout answered
      # @param into [Pathname] `root / peer.path`
      # @return [void]
      sig { abstract.params(peer: Peer, into: Pathname).void }
      def materialize(peer, into:); end
    end
  end
end

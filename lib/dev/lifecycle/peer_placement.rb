# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "manifest"
require_relative "peer"
require_relative "peer_destination"
require_relative "peer_layout"

module Dev
  module Lifecycle
    # Puts a build's peers into a bare destination: for each exported pin
    # whose integration contributes a PeerLayout, the layout says which
    # target the destination takes and where it lives under the root; this
    # class owns the protocol around that answer. A peer directory is
    # **idempotent on the artifact's hash**: a marker inside it records
    # the hash placed, and a peer whose marker already says so is left as
    # it is — a `dev run` loop materialises each peer once per lock, as
    # snappy's version-marker file did by hand. Anything else at the
    # directory — another hash, no marker, a hand-placed tree — is
    # replaced whole, never merged: the destination then holds exactly
    # what the pin's artifact is. Pins of an integration without a layout
    # are not placed: nothing bare resolves them, and nothing here knows
    # their layout.
    #
    # The layouts are fixed for a checkout and so constructor-owned; the
    # exports and the destination are per call.
    class PeerPlacement
      extend T::Sig

      # The file inside a placed peer's directory naming the hash it
      # holds: what the next placement reads to leave it alone.
      MARKER = ".dev-peer"

      # One peer after a placement: where it is, and whether this
      # placement materialised it or found it current.
      class PlacedPeer < T::Struct
        extend T::Sig

        const :peer, Peer
        const :dir, Pathname
        const :refreshed, T::Boolean

        # @return [String] `<target> <version> → <dir>`, `(current)` when left as it was
        sig { returns(String) }
        def to_s
          "#{peer} → #{dir}#{" (current)" unless refreshed}"
        end
      end

      # @param layouts [Hash{Symbol => PeerLayout}] by the integration whose pins each places
      sig { params(layouts: T::Hash[Symbol, PeerLayout]).void }
      def initialize(layouts:)
        @layouts = layouts
      end

      # Place the peers among +exports+ at +destination+.
      #
      # @param exports [Array<Manifest::Release::Export>] what the build exports
      # @param destination [PeerDestination]
      # @return [Array<PlacedPeer>] in export order; the exports no layout places are not among them
      # @raise [StandardError] a layout's refusal (PeerLayout#peer_of)
      sig { params(exports: T::Array[Manifest::Release::Export], destination: PeerDestination).returns(T::Array[PlacedPeer]) }
      def place(exports, destination)
        exports.filter_map do |export|
          layout = @layouts[export.address.integration]
          next if layout.nil?

          peer = layout.peer_of(export, destination)
          dir = destination.root / peer.path
          next PlacedPeer.new(peer:, dir:, refreshed: false) if current?(dir, peer)

          FileUtils.rm_rf(dir)
          dir.mkpath
          layout.materialize(peer, into: dir)
          (dir / MARKER).write(peer.integrity)
          PlacedPeer.new(peer:, dir:, refreshed: true)
        end
      end

      private

      # Whether the directory holds the peer already: its marker names the
      # same hash.
      #
      # @param dir [Pathname]
      # @param peer [Peer]
      # @return [Boolean]
      sig { params(dir: Pathname, peer: Peer).returns(T::Boolean) }
      def current?(dir, peer)
        marker = dir / MARKER
        marker.file? && marker.read == peer.integrity
      end
    end
  end
end

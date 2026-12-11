# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "channel"
require_relative "peer_destination"
require_relative "peer_placement"
require_relative "publisher"
require_relative "receipt"
require_relative "script_env"
require_relative "shell"
require_relative "shipment"
require_relative "track"

module Dev
  module Lifecycle
    # The script form of the Publisher port: the channel's `run:` line, run
    # at the project root once per selected archive with the archive and
    # its provenance in its env. The script owns the protocol and resolves
    # its own credentials; dev owns which archives reach it and what a
    # failure means. The archives are read-only input; what the script
    # unpacks or wraps goes in `DEV_SCRATCH`. The first failing run ends the
    # deploy, the archives before it shipped. A script has no way to say
    # what landed, so its receipt is the line that shipped.
    #
    # A script's destination is bare — nothing there resolves what the
    # archive was built against — so the shipment's peers are placed
    # before the run, in a stage of their own under the scratch
    # (`<scratch>/peers/<build>`), laid out as the runtime the script
    # ships to (PeerPlacement, against a PeerDestination::Stage beside the
    # archive); the script finds it as `DEV_PEERS`, set exactly when a peer
    # was placed. The stage is the shipment's: emptied before each run, so
    # a peer of the last deploy never rides along.
    #
    # The project root, the shell and the placement are fixed for a
    # checkout and so are constructor-owned; the shipments are per call.
    #
    # The channel's head is pointed: a `run:` line is run over its
    # destination once per deploy, and the destination holds what the last
    # deploy left there until the next one replaces it — a pointer the
    # script moves. dev reads nothing back from a script, so the pointer is
    # the script's to keep and never dev's to read.
    class ScriptPublisher
      extend T::Sig
      include Publisher

      # The script ended other than with exit 0 for one of the archives.
      class DeployScriptFailedError < RuntimeError; end

      # @return [String] the `run:` line as declared
      sig { returns(String) }
      attr_reader :command

      # Where a shipment's peers are staged, under the scratch.
      PEERS_DIR = "peers"

      # @param command [String] the channel's `run:` line, a shell command
      # @param project_root [Pathname] where the script runs
      # @param peers [PeerPlacement] what places a shipment's peers beside its archive
      # @param shell [Shell]
      sig { params(command: String, project_root: Pathname, peers: PeerPlacement, shell: Shell).void }
      def initialize(command:, project_root:, peers:, shell: Shell.new)
        @command = command
        @project_root = project_root
        @peers = peers
        @shell = shell
      end

      # @param shipments [Array<Shipment>] shipped in this order, one run each
      # @param channel [Channel]
      # @param track [Track] what `DEV_TRACK` carries
      # @param scratch [Pathname] what `DEV_SCRATCH` carries; created here
      # @return [Receipt] the `run:` line, as `dev help` renders it
      # @raise [DeployScriptFailedError] at the first archive the script fails on
      # @raise [Shell::SpawnError]
      # @raise [StandardError] a peer layout's refusal (PeerLayout#peer_of)
      sig { override.params(shipments: T::Array[Shipment], channel: Channel, track: Track, scratch: Pathname).returns(Receipt) }
      def publish(shipments, channel:, track:, scratch:)
        scratch.mkpath
        shipments.each do |shipment|
          env = ScriptEnv.for_deploy(shipment, channel: channel.name, track:, scratch:, peers: place_peers(shipment, scratch))
          status = @shell.run(["sh", "-c", @command], chdir: @project_root, env:)
          next if status.success?

          raise DeployScriptFailedError,
            "deploy script `#{@command}` for #{shipment.name} → #{channel} #{Shell.describe(status)}"
        end
        Receipt.new(summary: "run: #{@command}")
      end

      # Pointed: each deploy replaces what the destination holds.
      sig { override.returns(HeadStrategy) }
      def head_strategy
        HeadStrategy::Pointed
      end

      # The declaration as `dev help` renders it: the line itself.
      sig { returns(String) }
      def to_s
        @command
      end

      private

      # Place the shipment's peers in a stage of its own, emptied first.
      #
      # @param shipment [Shipment]
      # @param scratch [Pathname]
      # @return [Pathname, nil] the stage, or nil when no peer was placed
      sig { params(shipment: Shipment, scratch: Pathname).returns(T.nilable(Pathname)) }
      def place_peers(shipment, scratch)
        root = scratch / PEERS_DIR / shipment.name
        FileUtils.rm_rf(root)
        placed = @peers.place(shipment.exports, PeerDestination::Stage.new(root:, archive: shipment.archive))
        placed.empty? ? nil : root
      end
    end
  end
end

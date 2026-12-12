# typed: strict
# frozen_string_literal: true

require "pathname"
require "tmpdir"
require "dev/lifecycle/manifest"
require "dev/lifecycle/peer"
require "dev/lifecycle/peer_destination"
require "dev/lifecycle/peer_layout"
require "dev/lifecycle/unpacker"
require_relative "alpakit_plugin"
require_relative "artifact_store"
require_relative "dependency"
require_relative "ficsit_integration"
require_relative "ficsit_target"
require_relative "lockfile_store"

module Dev
  module Deps
    # The ficsit integration's side of Lifecycle::PeerLayout: where a
    # ficsit mod lives in a game root and which of its targets a
    # destination takes. The game loads a mod from
    # `<game root>/FactoryGame/Mods/<ModReference>/` — the directory the
    # mod manager (SMM) extracts a version's zip into, and the one `dev
    # run` and a `deploy` script's stage fill the same way from the
    # content-cached zip `dev up` fetched (FicsitIntegration).
    #
    # The target is the destination's to say: a runtime executes one
    # platform, so the peer is the pin's one target for it (the Linux
    # dedicated server takes `SML-server-linux64`); a stage holds the
    # build's own archive, which — an Alpakit zip — names the target it was
    # cooked for (AlpakitPlugin), and its peers go with it. A pin locking
    # two targets for one platform (the Windows client's and the Windows
    # server's) is ambiguous for a runtime that names only the platform,
    # and is refused naming both.
    #
    # What a peer is comes from the shipment's exports; the lock is read
    # only for the facts the integration owns about the pin — the hash the
    # placement is idempotent on and the cache key under it — and a lock
    # disagreeing with the export (the pin gone, or at another version) is
    # refused: the stage was built against the lock, and a shipment of
    # another's is not this host's to place.
    class FicsitPeerLayout
      extend T::Sig
      include Lifecycle::PeerLayout

      # The export names a mod this host's lock does not pin.
      class UnpinnedPeerError < StandardError; end

      # The lock pins the mod at another version than the export's.
      class PeerVersionMismatchError < StandardError; end

      # The pin locks no target the destination takes.
      class NoPeerTargetError < StandardError; end

      # The pin locks several targets the destination could take.
      class AmbiguousPeerTargetError < StandardError; end

      # The pin's locked target carries no hash to place by.
      class UnhashedPeerTargetError < StandardError; end

      # The target's zip is not in this host's content cache.
      class NotCachedError < StandardError; end

      # Where the game loads mods from, under its root.
      MODS_DIR = T.let(Pathname("FactoryGame/Mods"), Pathname)

      # @param project_root [Pathname] the checkout whose lock the pins are read from
      # @param store [ArtifactStore] the content cache holding the zips `dev up` fetched
      # @param unpacker [Lifecycle::Unpacker] what extracts a zip
      sig { params(project_root: Pathname, store: ArtifactStore, unpacker: Lifecycle::Unpacker).void }
      def initialize(project_root:, store:, unpacker: Lifecycle::Unpacker.new)
        @lock_store = T.let(LockfileStore.new(dir: project_root), LockfileStore)
        @store = store
        @unpacker = unpacker
        # One stage's archive is read once however many peers it has.
        @archive_targets = T.let({}, T::Hash[Pathname, FicsitTarget])
      end

      # @param export [Lifecycle::Manifest::Release::Export] a ficsit pin the build exports
      # @param destination [Lifecycle::PeerDestination]
      # @return [Lifecycle::Peer] the mod's target for the destination, at `FactoryGame/Mods/<ModReference>`
      # @raise [UnpinnedPeerError]
      # @raise [PeerVersionMismatchError]
      # @raise [NoPeerTargetError]
      # @raise [AmbiguousPeerTargetError]
      # @raise [UnhashedPeerTargetError]
      # @raise [LockfileStore::RetiredBuildLockError]
      sig { override.params(export: Lifecycle::Manifest::Release::Export, destination: Lifecycle::PeerDestination).returns(Lifecycle::Peer) }
      def peer_of(export, destination)
        pin = pin_of(export)
        locked = FicsitIntegration.locked_targets(pin)
        target = target_for(pin, locked.keys, destination)
        integrity = locked.fetch(target)["hash"] ||
          raise(UnhashedPeerTargetError, "#{pin.name}@#{pin.version} locks #{target.dependency_target(pin.name)} without a hash — run `dev deps update`")
        Lifecycle::Peer.new(export:, target: target.dependency_target(pin.name), path: MODS_DIR / pin.name, integrity:)
      end

      # Extract the target's content-cached zip into the mod's directory.
      #
      # @param peer [Lifecycle::Peer] one {#peer_of} answered
      # @param into [Pathname] `<root>/FactoryGame/Mods/<ModReference>`
      # @return [void]
      # @raise [NotCachedError]
      # @raise [Lifecycle::Unpacker::UnpackFailedError]
      sig { override.params(peer: Lifecycle::Peer, into: Pathname).void }
      def materialize(peer, into:)
        target = FicsitTarget.of_dependency_target(peer.target)
        # A ficsit pin always locks a version: SMR publishes nothing without one.
        key = FicsitIntegration.cache_key(name: peer.name, version: T.must(peer.export.version), target:, hash: peer.integrity)
        zip = @store.blob(key) ||
          raise(NotCachedError, "#{peer.target}@#{peer.export.version} is not in this host's cache — run `dev up --target <a target that builds for it>`")
        @unpacker.unpack(zip, into:)
      end

      private

      # The lock's pin for the export, at the export's version.
      #
      # @param export [Lifecycle::Manifest::Release::Export]
      # @return [Dependency]
      # @raise [UnpinnedPeerError]
      # @raise [PeerVersionMismatchError]
      sig { params(export: Lifecycle::Manifest::Release::Export).returns(Dependency) }
      def pin_of(export)
        pin = @lock_store.read.pin(export.address.id) ||
          raise(UnpinnedPeerError, "#{export.address.name} is exported but not pinned in this checkout's lock — the shipment was built against another lock")
        return pin if pin.version == export.version

        raise PeerVersionMismatchError,
          "#{export.address.name} is exported at #{export.version} but this checkout's lock pins #{pin.version} — the shipment was built against another lock"
      end

      # Which of the pin's locked targets the destination takes.
      #
      # @param pin [Dependency]
      # @param locked [Array<FicsitTarget>] the targets the pin locks
      # @param destination [Lifecycle::PeerDestination]
      # @return [FicsitTarget]
      # @raise [NoPeerTargetError]
      # @raise [AmbiguousPeerTargetError]
      sig { params(pin: Dependency, locked: T::Array[FicsitTarget], destination: Lifecycle::PeerDestination).returns(FicsitTarget) }
      def target_for(pin, locked, destination)
        case destination
        when Lifecycle::PeerDestination::Runtime then one_for_platform(pin, locked, destination.platform)
        when Lifecycle::PeerDestination::Stage then locked_as_archive(pin, locked, destination.archive)
        else T.absurd(destination)
        end
      end

      # The pin's one target for the platform a runtime executes.
      #
      # @param pin [Dependency]
      # @param locked [Array<FicsitTarget>]
      # @param platform [Lifecycle::Platform]
      # @return [FicsitTarget]
      # @raise [NoPeerTargetError]
      # @raise [AmbiguousPeerTargetError]
      sig { params(pin: Dependency, locked: T::Array[FicsitTarget], platform: Lifecycle::Platform).returns(FicsitTarget) }
      def one_for_platform(pin, locked, platform)
        candidates = locked.select { |target| target.platform == platform }
        return T.must(candidates.first) if candidates.one?

        names = ->(targets) { targets.map { |target| target.dependency_target(pin.name) }.join(", ") }
        if candidates.empty?
          raise NoPeerTargetError, "#{pin.name}@#{pin.version} locks no target for #{platform} (it locks #{names.call(locked)}) — run `dev deps update`"
        end

        raise AmbiguousPeerTargetError,
          "#{pin.name}@#{pin.version} locks #{names.call(candidates)} for #{platform}, and a runtime names only its platform — " \
            "nothing says which the runtime loads"
      end

      # The target the stage's own archive was cooked for, which the pin
      # must lock.
      #
      # @param pin [Dependency]
      # @param locked [Array<FicsitTarget>]
      # @param archive [Pathname] the build's archive, an Alpakit zip
      # @return [FicsitTarget]
      # @raise [NoPeerTargetError]
      sig { params(pin: Dependency, locked: T::Array[FicsitTarget], archive: Pathname).returns(FicsitTarget) }
      def locked_as_archive(pin, locked, archive)
        target = archive_target(archive)
        return target if locked.include?(target)

        raise NoPeerTargetError,
          "#{archive.basename} is built for #{target.dependency_target(pin.name)}, which #{pin.name}@#{pin.version} does not lock " \
            "(it locks #{locked.map { |locked_target| locked_target.dependency_target(pin.name) }.join(", ")}) — run `dev deps update`"
      end

      # The target an Alpakit archive names, read once per archive.
      #
      # @param archive [Pathname]
      # @return [FicsitTarget]
      # @raise [AlpakitPlugin::NotAPluginError] the archive is no Alpakit plugin
      sig { params(archive: Pathname).returns(FicsitTarget) }
      def archive_target(archive)
        @archive_targets[archive] ||= Dir.mktmpdir("dev-peer-archive-") do |tmpdir|
          AlpakitPlugin.read(@unpacker.unpack(archive, into: Pathname(tmpdir) / "plugin")).target
        end
      end
    end
  end
end

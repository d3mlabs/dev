# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "ficsit_peer"
require_relative "ficsit_target"

module Dev
  module Deps
    # SMR's multi-target plugin zip — the one file a mod version is
    # uploaded as when it is built for several targets
    # (`validateMultiTargetPlugin` in smr-api): every entry under a target
    # directory (`Windows/…`, `WindowsServer/…`, `LinuxServer/…`), each
    # directory holding one target's staged plugin with the same
    # `<ModRef>.uplugin` at its root — declaring the mod's peers
    # (FicsitPeer) as its `Plugins` references — and nothing at the zip's
    # own root. SMR splits it back into per-target downloads on its side.
    # Made by MultiTargetPluginMerger from the per-target zips; a value
    # once made.
    class MultiTargetPlugin < T::Struct
      extend T::Sig

      const :archive, Pathname
      const :mod_reference, String
      # In the order the shipments were merged, each once.
      const :targets, T::Array[FicsitTarget]
      # What the descriptor declares the mod requires, in export order.
      const :peers, T::Array[FicsitPeer]

      # @return [Integer] the zip's size in bytes
      sig { returns(Integer) }
      def size
        archive.size
      end

      # @return [String] `<ModRef> (<targets>)`, then `, requiring <peers>` when it declares any
      sig { returns(String) }
      def to_s
        described = "#{mod_reference} (#{targets.map(&:serialize).join(", ")})"
        peers.empty? ? described : "#{described}, requiring #{peers.join(", ")}"
      end
    end
  end
end

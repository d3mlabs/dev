# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/dependency_target"
require_relative "manifest"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # One exported pin as a destination takes it: which of the pin's
    # targets (the one the destination selects — `SML-server-linux64` for
    # the Linux server), where it lives under the destination's root
    # (`FactoryGame/Mods/SML`, the runtime's layout) and the integrity
    # hash of the artifact that goes there, what a placement is
    # idempotent on. A PeerLayout answers it from an export and a
    # PeerDestination; PeerPlacement acts on it.
    class Peer < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      const :export, Manifest::Release::Export
      const :target, Deps::DependencyTarget
      # Relative to the destination's root.
      const :path, Pathname
      # The lock's hash of the target's artifact (`SHA256=…`).
      const :integrity, String

      # @return [String] the pin's name
      sig { returns(String) }
      def name
        export.address.name
      end

      sig { returns(String) }
      def to_s
        "#{target} #{export.version}"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [export, target, path, integrity]
      end
    end
  end
end

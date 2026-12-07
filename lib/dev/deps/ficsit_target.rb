# typed: strict
# frozen_string_literal: true

require "dev/lifecycle/platform"
require_relative "dependency_target"

module Dev
  module Deps
    # A name outside FicsitTarget's set, at a boundary (a directory under a
    # plugin's `Content/Paks/`, a lock's target name). Beside the enum
    # rather than inside it: a T::Enum body may hold only its own values.
    class UnknownFicsitTargetError < ArgumentError; end

    # SMR's targets — the three things a mod version is built for
    # (`validation.AllowedTargets` in smr-api): the `targetName` of a
    # published version and the directories a multi-target plugin zip is
    # laid out in (`Windows/`, `WindowsServer/`, `LinuxServer/`). They are
    # Unreal's cooked-platform names, because Alpakit stages each target's
    # plugin under `Content/Paks/<cook platform>/` and names its zip
    # `<ModRef>-<cook platform>.zip` — which is how a per-target archive
    # says what target it is (AlpakitPlugin).
    #
    # That spelling is ficsit.app's, and stays inside the ficsit
    # integration. Everywhere dev names a mod's variant — the lock's
    # `targets:` block, a verb's operand — it is a DependencyTarget in
    # dev's grammar, and this enum is the one table between the two,
    # read both ways: the client is the mod itself (`SML-win64`), the
    # servers a `server` role on their platform (`SML-server-win64`,
    # `SML-server-linux64`). Client and server are a role, not a config:
    # their cross product with anything else is not uniform, as
    # `snappy` / `snappy-server` already are in dev.yml.
    class FicsitTarget < T::Enum
      extend T::Sig

      enums do
        Windows = new("Windows")
        WindowsServer = new("WindowsServer")
        LinuxServer = new("LinuxServer")
      end

      class << self
        extend T::Sig

        # The target a name spells — the deserialization every boundary
        # goes through.
        #
        # @param name [String]
        # @return [FicsitTarget]
        # @raise [UnknownFicsitTargetError]
        sig { params(name: String).returns(FicsitTarget) }
        def parse(name)
          try_deserialize(name) ||
            raise(UnknownFicsitTargetError, "unknown ficsit target #{name.inspect} (expected #{values.map(&:serialize).join(", ")})")
        end

        # The target a mod's dependency target names — the table read from
        # dev's side, as the integration reads the lock's `targets:` keys.
        #
        # @param target [DependencyTarget] one of the mod's targets, in dev's grammar
        # @return [FicsitTarget]
        # @raise [UnknownFicsitTargetError] if no SMR target has that role and platform
        sig { params(target: DependencyTarget).returns(FicsitTarget) }
        def of_dependency_target(target)
          values.find { |candidate| candidate.role == target.role && candidate.platform == target.platform } ||
            raise(UnknownFicsitTargetError,
              "#{target} names no ficsit target (expected #{values.map { |candidate| candidate.dependency_target(target.dependency) }.join(", ")})")
        end
      end

      # The target in dev's grammar, for one mod.
      #
      # @param mod_reference [String] the mod's name, as its pin is named
      # @return [DependencyTarget] e.g. SML-server-linux64
      sig { params(mod_reference: String).returns(DependencyTarget) }
      def dependency_target(mod_reference)
        DependencyTarget.new(dependency: mod_reference, role:, platform:)
      end

      # The role segment of the target's dev name: the game client is the
      # mod itself, a dedicated server a `server` role.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def role
        case self
        when Windows then nil
        when WindowsServer, LinuxServer then "server"
        else T.absurd(self)
        end
      end

      # The platform segment of the target's dev name.
      #
      # @return [Lifecycle::Platform]
      sig { returns(Lifecycle::Platform) }
      def platform
        case self
        when Windows, WindowsServer then Lifecycle::Platform::Win64
        when LinuxServer then Lifecycle::Platform::Linux64
        else T.absurd(self)
        end
      end

      # The name, as SMR and Alpakit spell it.
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        serialize
      end
    end
  end
end

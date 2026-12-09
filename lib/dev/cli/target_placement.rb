# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "placement"
require_relative "../value_equality"

module Dev
  module Cli
    # Where one declaration's targets execute, as the lock answers it: the
    # declaration's `environment:` bound into a Placement per declared
    # platform — one entry under nil for a declaration with no
    # `platforms:`. The
    # config axis never enters: an environment builds a platform, and every
    # config of it.
    #
    # Whether a placement produces a target's platform is asked of the host
    # alone. An image produces what the project placed in it, a claim the
    # build proves, so an image placement is always buildable. The host
    # produces this machine's platform, which holds on one machine and not
    # another — a Mac builds the editor's macos target on the host, the
    # Linux box cannot — and a dev.yml valid on both must load on both:
    # that question is answered here, per target, when a verb asks
    # (#buildable_here?, #assert_buildable_here!) and never at load.
    #
    # Executing a target (`dev run`) is another question of the same
    # placement: producing a platform and running its binaries differ for
    # an image that cross-compiles, so #executes? asks the placement's
    # environment what OS it runs rather than what the project builds in it.
    # Whether that environment runs another platform's binaries — a cross
    # edge's dependency, a build-host tool — is the same question asked of
    # wherever the build lands rather than of this machine
    # (#environment_executes?), and so is answerable at load.
    #
    # The value the lifecycle verbs dispatch by and `dev help build` prints
    # the environment column from, so neither re-reads the lock.
    class TargetPlacement
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A target of another declaration was asked for.
      class ForeignTargetError < ArgumentError; end

      # A target placed on the host asks for a platform this machine is not.
      class HostDoesNotProduceError < RuntimeError; end

      # @return [Lifecycle::TargetDeclaration]
      sig { returns(Lifecycle::TargetDeclaration) }
      attr_reader :declaration

      # @return [Hash{Lifecycle::Platform, nil => Placement}] one per declared
      #   platform, in declaration order; `{ nil => … }` for a platform-less target
      sig { returns(T::Hash[T.nilable(Lifecycle::Platform), Placement]) }
      attr_reader :placements

      # @return [Lifecycle::Platform] what `environment: host` produces here
      sig { returns(Lifecycle::Platform) }
      attr_reader :host_platform

      # @param declaration [Lifecycle::TargetDeclaration]
      # @param placements [Hash{Lifecycle::Platform, nil => Placement}] see #placements
      # @param host_platform [Lifecycle::Platform] this machine's platform
      sig do
        params(
          declaration: Lifecycle::TargetDeclaration,
          placements: T::Hash[T.nilable(Lifecycle::Platform), Placement],
          host_platform: Lifecycle::Platform,
        ).void
      end
      def initialize(declaration:, placements:, host_platform:)
        @declaration = declaration
        @placements = T.let(placements.dup.freeze, T::Hash[T.nilable(Lifecycle::Platform), Placement])
        @host_platform = host_platform
      end

      # Where one of the declaration's targets is declared to run.
      #
      # @param target [Lifecycle::Target] a target of #declaration
      # @return [Placement]
      # @raise [ForeignTargetError]
      sig { params(target: Lifecycle::Target).returns(Placement) }
      def placement_for(target)
        unless target.declaration == @declaration
          raise ForeignTargetError, "target '#{target}' is of '#{target.declaration}', not '#{@declaration}'"
        end

        # Every platform the declaration declares is a key (the binder
        # builds one entry per platform), so a target of it always resolves.
        @placements.fetch(target.platform)
      end

      # Whether this machine can produce +target+ where it is placed: always
      # in an image (what the image produces is the project's claim) and
      # for a platform-less target; on the host, only when the host is the
      # target's platform.
      #
      # @param target [Lifecycle::Target] a target of #declaration
      # @return [Boolean]
      # @raise [ForeignTargetError]
      sig { params(target: Lifecycle::Target).returns(T::Boolean) }
      def buildable_here?(target)
        platform = target.platform
        return true if platform.nil?

        placement = placement_for(target)
        case placement
        when Placement::Host then @host_platform == platform
        when Placement::Image then true
        else
          # simplecov:disable — the sealed placement has no third shape;
          # T.absurd keeps the static proof.
          T.absurd(placement)
          # simplecov:enable
        end
      end

      # Whether the environment +target+ is placed in executes its binaries:
      # always for a platform-less target; on the host, when the host is the
      # target's platform; in an image, when the image's OS is
      # (EnvironmentImage#executes?).
      #
      # @param target [Lifecycle::Target] a target of #declaration
      # @return [Boolean]
      # @raise [ForeignTargetError]
      sig { params(target: Lifecycle::Target).returns(T::Boolean) }
      def executes?(target)
        platform = target.platform
        return true if platform.nil?

        placement = placement_for(target)
        case placement
        when Placement::Host then @host_platform == platform
        when Placement::Image then placement.image.executes?(platform)
        else
          # simplecov:disable — the sealed placement has no third shape;
          # T.absurd keeps the static proof.
          T.absurd(placement)
          # simplecov:enable
        end
      end

      # Whether the environment +target+ is placed in executes binaries of
      # +platform+, wherever the build lands: in an image, when the
      # image's OS is +platform+ (EnvironmentImage#executes?); on the
      # host, when the host a build of +target+ lands on is — a host
      # produces only its own platform (#buildable_here?), so a
      # platform-bound build lands on a host of its platform, and a
      # platform-less one on any host, this machine included. The same
      # answer on every machine for a platform-bound target, which is
      # what lets a cross edge be checked at load (CrossEdgeCheck).
      #
      # @param target [Lifecycle::Target] a target of #declaration
      # @param platform [Lifecycle::Platform] the platform of what the build would run
      # @return [Boolean]
      # @raise [ForeignTargetError]
      sig { params(target: Lifecycle::Target, platform: Lifecycle::Platform).returns(T::Boolean) }
      def environment_executes?(target, platform)
        placement = placement_for(target)
        case placement
        when Placement::Host then (target.platform || @host_platform) == platform
        when Placement::Image then placement.image.executes?(platform)
        else
          # simplecov:disable — the sealed placement has no third shape;
          # T.absurd keeps the static proof.
          T.absurd(placement)
          # simplecov:enable
        end
      end

      # Refuse +target+ when this machine cannot produce it, naming the fix.
      #
      # @param target [Lifecycle::Target] a target of #declaration
      # @return [void]
      # @raise [ForeignTargetError]
      # @raise [HostDoesNotProduceError]
      sig { params(target: Lifecycle::Target).void }
      def assert_buildable_here!(target)
        return if buildable_here?(target)

        raise HostDoesNotProduceError,
          "`#{target}` builds on the host, and this host is #{@host_platform}, which does not produce #{target.platform}; " \
            "build it on a #{target.platform} host, or name an image whose toolchain produces #{target.platform} " \
            "under `environment:`"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@declaration, @placements, @host_platform]
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "dev/lifecycle/platform"
require_relative "../value_equality"

module Dev
  module Deps
    # One of a dependency's targets — a variant its publisher put on the
    # forge — named in dev's target grammar: `<dependency>[-<role>][-<platform>]`,
    # the grammar dev.yml's own targets follow (`snappy-server-linux64`). The
    # dependency's name is the first segment, the platform the last when it
    # is one of dev's platform ids, and whatever stands between is the
    # role (`server`); a dependency with one universal artifact has one
    # target named by the dependency alone.
    #
    # The forge's own spelling of the variant (ficsit.app's `LinuxServer`,
    # steamcmd's `linux`) is its integration's business: a target name is
    # what the lock's per-pin `targets:` block is keyed by and what a verb
    # names, so the name is the same whatever forge publishes it.
    class DependencyTarget
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A target name that is not the dependency's: neither its name nor
      # its name followed by a segment.
      class NotOfDependencyError < ArgumentError; end

      SEPARATOR = "-"

      # @return [String] the dependency's name, the name's first segment
      sig { returns(String) }
      attr_reader :dependency

      # @return [String, nil] the role between the name and the platform
      sig { returns(T.nilable(String)) }
      attr_reader :role

      # @return [Lifecycle::Platform, nil] the platform the variant runs on;
      #   nil for a variant with nothing platform-specific
      sig { returns(T.nilable(Lifecycle::Platform)) }
      attr_reader :platform

      class << self
        extend T::Sig

        # The target a name spells, read against the dependency it is of —
        # the deserialization every boundary (the lock, a verb's operand)
        # goes through.
        #
        # @param name [String] a target name as written
        # @param dependency [String] the dependency's name
        # @return [DependencyTarget]
        # @raise [NotOfDependencyError]
        sig { params(name: String, dependency: String).returns(DependencyTarget) }
        def parse(name, dependency:)
          unless name == dependency || name.start_with?("#{dependency}#{SEPARATOR}")
            raise NotOfDependencyError, "#{name.inspect} is not a target of #{dependency}"
          end

          segments = name.delete_prefix(dependency).delete_prefix(SEPARATOR).split(SEPARATOR)
          platform = Lifecycle::Platform.id?(segments.last.to_s) ? Lifecycle::Platform.parse(T.must(segments.pop)) : nil
          role = segments.empty? ? nil : segments.join(SEPARATOR)
          new(dependency:, role:, platform:)
        end
      end

      # @param dependency [String] the dependency's name
      # @param role [String, nil] the role segment, if any
      # @param platform [Lifecycle::Platform, nil] the platform segment, if any
      sig { params(dependency: String, role: T.nilable(String), platform: T.nilable(Lifecycle::Platform)).void }
      def initialize(dependency:, role: nil, platform: nil)
        @dependency = dependency
        @role = role
        @platform = platform
        freeze
      end

      # The name, in dev's target grammar.
      #
      # @return [String] e.g. "SML-server-linux64"
      sig { returns(String) }
      def name
        [dependency, role, platform&.serialize].compact.join(SEPARATOR)
      end

      sig { returns(String) }
      def to_s
        name
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [dependency, role, platform]
      end
    end
  end
end

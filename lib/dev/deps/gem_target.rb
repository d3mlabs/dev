# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../lifecycle/file_selection"
require_relative "../lifecycle/packager_spec"
require_relative "../lifecycle/target_declaration"
require_relative "../value_equality"

module Dev
  module Deps
    # A target the project ships as a gem (dev#941): `packager: rubygem` on
    # a dev.yml target, read as what the lock needs to know of it — the
    # gem's name, directory and files (the packager's declaration), the
    # target's name (the Gemfile group the gem and its runtime deps select
    # as), its `desc` (the authored gemspec's summary) and the groups whose
    # bundler rows are its runtime dependencies (the target's `deps`
    # closure: Lifecycle::Closure#groups, or the declaration's own `deps`
    # when the lock is not yet in step to build a closure over).
    #
    # Built at the composition root, where the manifest is, and handed to
    # the lockers that render from it (BundlerLocker).
    class GemTarget < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      const :spec, Lifecycle::PackagerSpec::Rubygem
      const :target, String
      const :summary, String
      const :groups, T::Array[Symbol]

      class << self
        extend T::Sig

        # The gem target +declaration+ is, or nil when it is packaged
        # otherwise.
        #
        # @param declaration [Lifecycle::TargetDeclaration]
        # @param groups [Array<Symbol>] the groups the target's pins install from
        # @return [GemTarget, nil]
        sig { params(declaration: Lifecycle::TargetDeclaration, groups: T::Array[Symbol]).returns(T.nilable(GemTarget)) }
        def of(declaration, groups:)
          spec = declaration.packager
          return nil unless spec.is_a?(Lifecycle::PackagerSpec::Rubygem)

          new(spec:, target: declaration.name, summary: declaration.desc, groups:)
        end
      end

      # @return [String] the gem's name
      sig { returns(String) }
      def name
        spec.name
      end

      # @return [String] the gem's directory, relative to the project root
      sig { returns(String) }
      def root
        spec.root
      end

      # @return [Lifecycle::FileSelection] which files of the root the gem ships
      sig { returns(Lifecycle::FileSelection) }
      def files
        spec.files
      end

      # @return [String] the gemspec's path, relative to the project root
      sig { returns(String) }
      def gemspec
        spec.gemspec
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [spec, target, summary, groups]
      end
    end
  end
end

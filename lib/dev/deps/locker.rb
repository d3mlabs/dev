# typed: strict
# frozen_string_literal: true

require_relative "lockfile"
require_relative "scoped_declaration"

module Dev
  module Deps
    # Whole-set solve step for integrations whose ecosystem tool owns
    # dependency resolution.
    #
    # A Locker takes every declaration of its integration type at once and
    # delegates the joint solve to the external tool (bundler's `bundle
    # lock`), materializing the tool's own lockfile. The integration's
    # Repository then reads that lockfile back as a fact universe.
    # Repositories answer per-package questions; lockers solve whole sets.
    # Integrations without a tool-owned solve have no Locker. See
    # docs/deps-architecture.md.
    #
    # A whole-set solve is where a subset lock cannot be a filter: the tool
    # is told which of its packages float (`bundle lock --update <gem>`)
    # and keeps the rest of its own lockfile, so the names reach the
    # Locker rather than the Resolver.
    class Locker
      extend T::Sig

      # Solve the whole declaration set, materializing the tool's lockfile.
      #
      # @param declarations [Array<ScopedDeclaration>] every declaration
      #   of this integration type
      # @param floating [Array<String>] the names among them the lock
      #   moves; the tool keeps its lockfile where the rest still satisfies
      # @param lockfile [Lockfile] the lock as it stands when the tool
      #   solves — the interpreters it must solve under are pinned
      # @return [void]
      sig { overridable.params(declarations: T::Array[ScopedDeclaration], floating: T::Array[String], lockfile: Lockfile).void }
      def lock(declarations, floating:, lockfile:)
        raise NotImplementedError, "#{self.class}#lock must be implemented"
      end
    end
  end
end

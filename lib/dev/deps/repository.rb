# typed: strict
# frozen_string_literal: true

require_relative "dependency"
require_relative "package"
require_relative "package_address"
require_relative "package_version"

module Dev
  module Deps
    # Source adapter over one integration's package universe: given an
    # identity, report the versions the backing service offers and the facts
    # attached to them.
    #
    # Facts only — a Fowler-style repository. A Repository never sees a
    # requirement, never selects a version, and has no lifecycle: it is fully
    # functional from construction, a pure function of (id, datastore).
    # Requirement evaluation belongs to the integration's VersionScheme,
    # selection to the Resolver, and whole-set solves (bundle lock) to the
    # integration's Locker. See docs/deps-architecture.md.
    class Repository
      extend T::Sig

      # The universe has no package under the requested identity.
      class PackageNotFoundError < StandardError; end

      # A revision was addressed against an integration whose universe has no
      # continuous space (nothing exists outside the published versions).
      class NoAddressableSpaceError < StandardError; end

      # The universe's local index could not be refreshed (refresh!): the
      # queries that follow read the index as it was.
      class RefreshError < StandardError; end

      # Bring the universe's local index up to today, where the universe is
      # read through one (brew's). Most universes are read live and have
      # nothing to refresh.
      #
      # @return [void]
      # @raise [RefreshError] if the refresh fails
      sig { overridable.void }
      def refresh!; end

      # Report the package under this identity: every discrete, published
      # version the universe offers, with its facts.
      #
      # Identity in, universe out — nothing else crosses this seam. The
      # declaration's requirement never reaches a repository (evaluation
      # is VersionScheme's job, choosing is the Resolver's), where the
      # universe lives rides PackageAddress#coordinate, and install instructions
      # (ScopedDeclaration#materialization) are merged into the pin by the
      # Resolver. This is the I/O operation: for degenerate universes (url,
      # cask) the query is the observation itself.
      #
      # @param id [PackageAddress] the package's identity
      # @return [Package] the available versions and their facts
      # @raise [PackageNotFoundError] if the universe has no such package
      sig { params(id: PackageAddress).returns(Package) }
      def find(id)
        raise NotImplementedError, "#{self.class}#find must be implemented"
      end

      # The address a pin of this universe was resolved at: the inverse of
      # find, read back from what find stamped on the version. A universe
      # addressed by name alone — the base — has no coordinate; a
      # repository whose declarations name one (a tap, a repo, a floor, an
      # app on its branch) overrides this beside find, so the two cannot
      # disagree on where the coordinate lives in the pin. find casts the
      # coordinate to its channel's kind; address_of rebuilds that kind.
      #
      # @param pin [Dependency] a pin this repository's find minted
      # @return [PackageAddress] the address find was asked for
      sig { overridable.params(pin: Dependency).returns(PackageAddress) }
      def address_of(pin)
        PackageAddress.new(integration: pin.integration, name: pin.name)
      end

      # Lift an addressable revision into a version — the continuous-space
      # counterpart of find.
      #
      # Where find queries the discrete published universe (I/O against the
      # backing service), at lifts an address the author already chose: pure,
      # no I/O, ever. The address is trusted at resolve time and
      # dereferenced/verified at install — the same pin-as-assertion
      # semantics a Steam buildid has. No scheme runs over the result and the
      # Resolver mints the pin from it directly: a revision forgoes
      # resolution by definition.
      #
      # Overriding this method is what declares that an integration has a
      # continuous space at all (git commit SHAs, exact Xcode versions); the
      # base refuses, and the Resolver lets that refusal propagate.
      #
      # @param id [PackageAddress] the package's identity
      # @param revision [String] address in the ecosystem's canonical spelling
      # @return [PackageVersion] the lifted version and its facts
      # @raise [NoAddressableSpaceError] unless the integration overrides
      sig { params(id: PackageAddress, revision: String).returns(PackageVersion) }
      def at(id, revision)
        raise NoAddressableSpaceError,
          "#{self.class} has no addressable space: #{id.name} cannot be pinned at #{revision.inspect}"
      end
    end
  end
end

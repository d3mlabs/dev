# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "package_id"
require_relative "coordinate"

module Dev
  module Deps
    # Where a package is read from: its identity (PackageId — integration
    # and name) at the coordinate its declaration named, where the channel
    # has one — a brew tap, a git or GitHub repository, an image's floor, a
    # Steam app on its branch (Coordinate). Registry-backed channels have
    # none: the name alone is the address.
    #
    # This is what crosses the repository seam: `find(address)` reports the
    # package there, `address_of(pin)` reads the address back from a pin
    # find minted. The identity inside it is what the lock, the merge and
    # the Resolver key on (`id`); the coordinate is not part of identity —
    # one package declared at two coordinates is a conflict the Resolver
    # refuses, never two packages.
    #
    # A plain value class rather than Data.define: `coordinate` carries a default,
    # and Data.define with a keyword-args initialize override is rejected by
    # Sorbet at `typed: strict` (error 4010).
    #
    # An address also has a wire form (`to_json_hash` / `from_json_hash`):
    # what `release.json` records for each pin an archive exports, so a
    # consumer of the release declares the pin at the address the upstream
    # read it from. The coordinate is written self-describing by key
    # (`{"repo": "owner/name"}`, `{"tap": …}`, `{"git": …}`, `{"url": …}`,
    # `{"image": …}`, `{"steam": {"app", "branch"}}`), one key per kind.
    #
    # See docs/deps-architecture.md for the ontology this belongs to.
    class PackageAddress
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A written coordinate of none of the kinds (or not an object at all).
      class UnknownCoordinateFormError < ArgumentError; end

      # The written coordinate's key per kind, in `Coordinate`'s order.
      TAP_KEY = "tap"
      REPO_KEY = "repo"
      GIT_KEY = "git"
      URL_KEY = "url"
      IMAGE_KEY = "image"
      STEAM_KEY = "steam"

      # @return [Symbol] the integration whose universe this package lives in
      sig { returns(Symbol) }
      attr_reader :integration

      # @return [String] the package's name within that universe
      sig { returns(String) }
      attr_reader :name

      # @return [Coordinate, nil] where the universe lives within the channel
      sig { returns(T.nilable(Coordinate)) }
      attr_reader :coordinate

      # @param integration [Symbol] :bundler, :ficsit, :cmake, …
      # @param name [String] the package's name within that integration
      # @param coordinate [Coordinate, nil] where the universe lives within
      #   the channel; nil for registry-backed types, where the name alone
      #   identifies the package
      sig { params(integration: Symbol, name: String, coordinate: T.nilable(Coordinate)).void }
      def initialize(integration:, name:, coordinate: nil)
        @integration = integration
        @name = name
        @coordinate = coordinate
        freeze
      end

      # @return [PackageId] the package this address reads
      sig { returns(PackageId) }
      def id
        PackageId.new(integration:, name:)
      end

      # @return [Hash] the wire form: `integration`, `name`, and `coordinate`
      #   where the address has one
      sig { returns(T::Hash[String, T.untyped]) }
      def to_json_hash
        hash = T.let({ "integration" => integration.to_s, "name" => name }, T::Hash[String, T.untyped])
        written = coordinate
        hash["coordinate"] = coordinate_json_hash(written) if written
        hash
      end

      # @return [Array] the members that constitute the address
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [integration, name, coordinate]
      end

      class << self
        extend T::Sig

        # @param hash [Hash] an address as `to_json_hash` writes it
        # @return [PackageAddress]
        # @raise [KeyError] if `integration` or `name` is missing
        # @raise [UnknownCoordinateFormError] if `coordinate` is of no known kind, or an
        #   image coordinate is not `<host>/<repository>:<tag>`
        sig { params(hash: T::Hash[String, T.untyped]).returns(PackageAddress) }
        def from_json_hash(hash)
          written = hash["coordinate"]
          new(
            integration: hash.fetch("integration").to_s.to_sym,
            name: hash.fetch("name").to_s,
            coordinate: written.nil? ? nil : coordinate_from_json_hash(written),
          )
        end

        private

        # @param written [Object] the `coordinate` member, an object keyed by its kind
        # @return [Coordinate]
        # @raise [UnknownCoordinateFormError]
        sig { params(written: T.untyped).returns(Coordinate) }
        def coordinate_from_json_hash(written)
          raise UnknownCoordinateFormError, "coordinate #{written.inspect}: expected an object keyed by its kind" unless written.is_a?(Hash)

          case written.keys
          when [TAP_KEY] then TapName.new(name: written.fetch(TAP_KEY).to_s)
          when [REPO_KEY] then RepoSlug.new(slug: written.fetch(REPO_KEY).to_s)
          when [GIT_KEY] then GitRemote.new(url: written.fetch(GIT_KEY).to_s)
          when [URL_KEY] then Url.new(url: written.fetch(URL_KEY).to_s)
          when [IMAGE_KEY] then ImageRef.parse(written.fetch(IMAGE_KEY).to_s)
          when [STEAM_KEY]
            steam = written.fetch(STEAM_KEY)
            SteamBranch.new(app: steam.fetch("app").to_s, branch: steam.fetch("branch").to_s)
          else
            raise UnknownCoordinateFormError,
              "coordinate #{written.inspect}: expected one key of #{[TAP_KEY, REPO_KEY, GIT_KEY, URL_KEY, IMAGE_KEY, STEAM_KEY].join(", ")}"
          end
        rescue ImageRef::FormatError => e
          raise UnknownCoordinateFormError, "coordinate #{written.inspect}: #{e.message}"
        end
      end

      private

      # @param written [Coordinate]
      # @return [Hash] the coordinate keyed by its kind
      sig { params(written: Coordinate).returns(T::Hash[String, T.untyped]) }
      def coordinate_json_hash(written)
        case written
        when TapName then { TAP_KEY => written.name }
        when RepoSlug then { REPO_KEY => written.slug }
        when GitRemote then { GIT_KEY => written.url }
        when Url then { URL_KEY => written.url }
        when ImageRef then { IMAGE_KEY => "#{written.path}:#{written.tag}" }
        when SteamBranch then { STEAM_KEY => { "app" => written.app, "branch" => written.branch } }
        else T.absurd(written)
        end
      end
    end
  end
end

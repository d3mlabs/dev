# typed: strict
# frozen_string_literal: true

require "json"
require "pathname"
require "time"
require "dev/version"
require "dev/deps/admission"
require "dev/deps/dependency"
require "dev/deps/package_address"
require_relative "target"
require_relative "build_id"
require_relative "git_state"
require_relative "release_tag"
require_relative "target_declaration"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # The manifest of a lifecycle node, one variant per kind: an artifact
    # (`build-id.json`, beside the archive in the store) and a release
    # (`release.json`, an asset of the GitHub release). A deploy produces no
    # node; its record is a GitHub Deployment.
    #
    # The variants share a Stamp (when, by which dev, under which schema)
    # and each owns its `current?` rule. Sealed, so a reader matching on the
    # variant has a T.absurd proof.
    #
    # The files are string-keyed JSON. A build is written as its
    # fully-qualified name and read back through the grammar, which is why
    # reading needs the project's targets.
    module Manifest
      extend T::Sig
      extend T::Helpers
      # Every includer is an Object; this tells Sorbet the Object protocol
      # exists on a value typed as the interface.
      include Kernel
      abstract!
      sealed!

      # No manifest file where one was asked for.
      class MissingManifestError < RuntimeError; end

      # A file that cannot be read as this kind of manifest: bad JSON, a
      # missing key, a value outside the vocabulary, a build the project no
      # longer declares.
      class MalformedManifestError < RuntimeError; end

      # The on-disk shape's version; bumped when a reader of today's shape
      # could not read tomorrow's.
      SCHEMA = 1
      INSTANT_FORMAT = "%Y-%m-%dT%H:%M:%SZ"

      JsonHash = T.type_alias { T::Hash[String, T.untyped] }

      # What every manifest records about its own writing: the schema it
      # follows, the dev that wrote it, and when.
      class Stamp < T::Struct
        extend T::Sig

        const :schema, Integer
        const :dev_version, String
        const :written_at, Time

        class << self
          extend T::Sig

          # A stamp for a manifest written now, by this dev.
          #
          # @param dev_version [String] (injectable for tests)
          # @param now [Time] (injectable for tests)
          # @return [Stamp]
          sig { params(dev_version: String, now: Time).returns(Stamp) }
          def now(dev_version: Dev::Version.current, now: Time.now)
            new(schema: SCHEMA, dev_version:, written_at: now.utc)
          end

          # @param hash [Hash] the `stamp` object of a manifest
          # @return [Stamp]
          # @raise [KeyError, TypeError, ArgumentError] on a malformed shape —
          #   the enclosing manifest's reader maps them
          sig { params(hash: JsonHash).returns(Stamp) }
          def from_json_hash(hash)
            new(
              schema: Integer(hash.fetch("schema")),
              dev_version: hash.fetch("dev_version").to_s,
              written_at: Time.iso8601(hash.fetch("written_at").to_s),
            )
          end
        end

        # @return [Hash] the JSON shape
        sig { returns(JsonHash) }
        def to_json_hash
          { "schema" => schema, "dev_version" => dev_version, "written_at" => written_at.utc.strftime(INSTANT_FORMAT) }
        end
      end

      sig { abstract.returns(Stamp) }
      def stamp; end

      # The file this kind of manifest is written to, inside its node's
      # directory.
      sig { abstract.returns(String) }
      def file_name; end

      # Whether the node this manifest describes is up to date with respect
      # to a working tree.
      #
      # @param state [GitState] the tree as it is now
      # @return [Boolean]
      sig { abstract.params(state: GitState).returns(T::Boolean) }
      def current?(state); end

      # @return [Hash] the JSON shape
      sig { abstract.returns(JsonHash) }
      def to_json_hash; end

      # Write the manifest into its node's directory (which must exist).
      #
      # @param dir [Pathname]
      # @return [void]
      sig { params(dir: Pathname).void }
      def write(dir)
        (dir / file_name).write("#{JSON.pretty_generate(to_json_hash)}\n")
      end

      class << self
        extend T::Sig

        # Read and parse one manifest file, mapping every way the file can
        # fail to read to the manifest errors.
        #
        # @param path [Pathname] the file
        # @yieldparam hash [Hash] the parsed document
        # @yieldreturn [Manifest] the variant
        # @return [Manifest]
        # @raise [MissingManifestError]
        # @raise [MalformedManifestError]
        sig do
          type_parameters(:M).params(path: Pathname, blk: T.proc.params(hash: JsonHash).returns(T.type_parameter(:M)))
            .returns(T.type_parameter(:M))
        end
        def read_file(path, &blk)
          raise MissingManifestError, "no #{path.basename} at #{path.dirname}" unless path.file?

          document = JSON.parse(path.read)
          raise MalformedManifestError, "#{path}: expected a JSON object" unless document.is_a?(Hash)

          yield(document)
        rescue JSON::ParserError, KeyError, TypeError, ArgumentError => e
          raise MalformedManifestError, "#{path}: #{e.message}"
        end
      end

      # `build-id.json`: what one artifact in the store was packaged from.
      # Current when the tree it was packaged from was clean and is the
      # tree as it is now, so `package` rebuilds on any change and `deploy`
      # refuses a stale one.
      class Artifact
        extend T::Sig
        extend T::Helpers
        include Manifest
        final!
        include Dev::ValueEquality::Derived

        FILE_NAME = "build-id.json"

        sig(:final) { override.returns(Stamp) }
        attr_reader :stamp

        # @return [Target] the build this artifact is of
        sig(:final) { returns(Target) }
        attr_reader :target

        # @return [GitState] the tree the artifact was packaged from
        sig(:final) { returns(GitState) }
        attr_reader :state

        # @return [Time] when the packager finished
        sig(:final) { returns(Time) }
        attr_reader :packaged_at

        # @return [String] the builder that made the stage (`script`,
        #   `checkout`, or an integration's name)
        sig(:final) { returns(String) }
        attr_reader :builder

        # @return [String, nil] the builder's own version (an engine tag),
        #   when it has one
        sig(:final) { returns(T.nilable(String)) }
        attr_reader :builder_version

        sig(:final) { returns(BuildId) }
        attr_reader :build_id

        # @return [String] the archive's file name beside this manifest
        sig(:final) { returns(String) }
        attr_reader :archive

        # @return [String] the archive's SHA-256, hex
        sig(:final) { returns(String) }
        attr_reader :archive_sha256

        sig(:final) do
          params(
            stamp: Stamp,
            target: Target,
            state: GitState,
            packaged_at: Time,
            builder: String,
            builder_version: T.nilable(String),
            build_id: BuildId,
            archive: String,
            archive_sha256: String,
          ).void
        end
        def initialize(stamp:, target:, state:, packaged_at:, builder:, builder_version:, build_id:, archive:, archive_sha256:)
          @stamp = stamp
          @target = target
          @state = state
          @packaged_at = T.let(packaged_at.utc, Time)
          @builder = builder
          @builder_version = builder_version
          @build_id = build_id
          @archive = archive
          @archive_sha256 = archive_sha256
          freeze
        end

        class << self
          extend T::Sig

          # The manifest in an artifact's directory.
          #
          # @param dir [Pathname] the artifact's directory
          # @param targets [Array<TargetDeclaration>] the project's declared targets
          # @return [Artifact]
          # @raise [MissingManifestError]
          # @raise [MalformedManifestError]
          sig(:final) { params(dir: Pathname, targets: T::Array[TargetDeclaration]).returns(Artifact) }
          def read(dir, targets:)
            Manifest.read_file(dir / FILE_NAME) { |hash| from_json_hash(hash, targets:) }
          end

          # @param hash [Hash] the parsed document
          # @param targets [Array<TargetDeclaration>]
          # @return [Artifact]
          # @raise [KeyError, TypeError, ArgumentError] on a malformed shape
          #   (Manifest.read_file maps them)
          sig(:final) { params(hash: JsonHash, targets: T::Array[TargetDeclaration]).returns(Artifact) }
          def from_json_hash(hash, targets:)
            new(
              stamp: Stamp.from_json_hash(hash.fetch("stamp")),
              target: Target.parse(hash.fetch("build").to_s, targets),
              state: GitState.new(sha: hash.fetch("sha")&.to_s, dirty: hash.fetch("dirty") == true),
              packaged_at: Time.iso8601(hash.fetch("packaged_at").to_s),
              builder: hash.fetch("builder").to_s,
              builder_version: hash.fetch("builder_version")&.to_s,
              build_id: BuildId.new(hash.fetch("build_id").to_s),
              archive: hash.fetch("archive").to_s,
              archive_sha256: hash.fetch("archive_sha256").to_s,
            )
          end
        end

        sig(:final) { override.returns(String) }
        def file_name
          FILE_NAME
        end

        # Packaged from a clean tree at the commit the tree is at now.
        sig(:final) { override.params(state: GitState).returns(T::Boolean) }
        def current?(state)
          state.clean? && clean_at?(state.sha)
        end

        # Packaged from a clean tree at a given commit — what the next clean
        # `package` at that commit reuses, whatever the tree carries now.
        # The half of `current?` that is the artifact's own: `dev cache gc`
        # keeps by it, since the operator's uncommitted edits are not the
        # artifact's staleness.
        #
        # @param sha [String, nil] a commit; nil (no checkout) is clean at nothing
        # @return [Boolean]
        sig(:final) { params(sha: T.nilable(String)).returns(T::Boolean) }
        def clean_at?(sha)
          @state.clean? && @state.sha == sha
        end

        sig(:final) { override.returns(JsonHash) }
        def to_json_hash
          {
            "stamp" => @stamp.to_json_hash,
            "build" => @target.name,
            "sha" => @state.sha,
            "dirty" => @state.dirty,
            "packaged_at" => @packaged_at.strftime(INSTANT_FORMAT),
            "builder" => @builder,
            "builder_version" => @builder_version,
            "build_id" => @build_id.to_s,
            "archive" => @archive,
            "archive_sha256" => @archive_sha256,
          }
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [to_json_hash]
        end
      end

      # `release.json`: what a cut made: the tag, its commit, and the
      # archives attached to the GitHub release with the build ids they
      # were packaged under and the pins each exports to a consumer of it.
      # Always current: the tag is immutable.
      class Release
        extend T::Sig
        extend T::Helpers
        include Manifest
        final!
        include Dev::ValueEquality::Derived

        FILE_NAME = "release.json"

        # One pin an archive exports — a pin of a group its build's
        # declaration `exports:` — as a consumer of the release declares
        # it: the address the upstream read the package at, the version
        # the upstream locked, and the targets (in dev's grammar) its pin
        # locks, empty for a universal artifact. Read on the consuming side
        # without the upstream's target grammar: nothing here names a
        # build.
        #
        # An export carries the pin: its source, integrity and the
        # integration's facts (the pin's metadata, less what the consumer's
        # own walk restates), so the consumer mints it at that version
        # without asking a universe that may no longer offer it (a brew
        # formula moved on). One written before exports carried the pin —
        # a coordinate — has none of these, and the consumer resolves it
        # against the universe as before.
        class Export
          extend T::Sig
          include Dev::ValueEquality::Derived

          # The keys of the carried pin, beside the address, version and targets.
          SOURCE = "source"
          HASH = "hash"
          METADATA = "metadata"

          # @return [Deps::PackageAddress] where the upstream read the package
          sig { returns(Deps::PackageAddress) }
          attr_reader :address

          # @return [String, nil] the version the upstream locked; nil on a
          #   cask, which Homebrew names no version for — the name is the
          #   whole coordinate, and a consumer takes any
          sig { returns(T.nilable(String)) }
          attr_reader :version

          # @return [Array<String>] the targets the pin locks, in dev's grammar
          sig { returns(T::Array[String]) }
          attr_reader :targets

          # @return [String, nil] the service's exact reference for the
          #   version, as the upstream's pin holds it
          sig { returns(T.nilable(String)) }
          attr_reader :source

          # @return [String, nil] the pin's integrity digest, where it has
          #   one (the lock's `hash`; named as PackageVersion names it,
          #   clear of Object#hash)
          sig { returns(T.nilable(String)) }
          attr_reader :digest

          # @return [Hash, nil] the integration's facts about the pin; nil
          #   on a coordinate export
          sig { returns(T.nilable(JsonHash)) }
          attr_reader :metadata

          # @param address [Deps::PackageAddress]
          # @param version [String, nil] nil on a cask alone
          # @param targets [Array<String>]
          # @param source [String, nil]
          # @param digest [String, nil]
          # @param metadata [Hash, nil] present on a carried export, even empty
          sig do
            params(
              address: Deps::PackageAddress, version: T.nilable(String), targets: T::Array[String],
              source: T.nilable(String), digest: T.nilable(String), metadata: T.nilable(JsonHash),
            ).void
          end
          def initialize(address:, version:, targets:, source: nil, digest: nil, metadata: nil)
            @address = address
            @version = version
            @targets = T.let(targets.freeze, T::Array[String])
            @source = source
            @digest = digest
            @metadata = T.let(metadata&.freeze, T.nilable(JsonHash))
            freeze
          end

          # @return [Boolean] whether the export carries the pin, so a
          #   consumer mints it without a universe
          sig { returns(T::Boolean) }
          def carried?
            !metadata.nil?
          end

          # @return [Array] the members that constitute identity
          sig { override.returns(T::Array[T.anything]) }
          def equality_members
            [address, version, targets, source, digest, metadata]
          end

          class << self
            extend T::Sig

            # @param hash [Hash] one entry of an archive's `exports`
            # @return [Export]
            # @raise [KeyError, TypeError, ArgumentError] on a malformed
            #   shape — a version missing from any export but a cask's
            sig { params(hash: JsonHash).returns(Export) }
            def from_json_hash(hash)
              targets = hash.fetch("targets")
              raise TypeError, "targets: expected a list" unless targets.is_a?(Array)

              metadata = hash[METADATA]
              raise TypeError, "#{METADATA}: expected an object" unless metadata.nil? || metadata.is_a?(Hash)

              address = Deps::PackageAddress.from_json_hash(hash)
              version = address.integration == Deps::Dependency::CASK_INTEGRATION ? hash["version"]&.to_s : hash.fetch("version").to_s

              new(
                address:,
                version:,
                targets: targets.map(&:to_s),
                source: hash[SOURCE]&.to_s,
                digest: hash[HASH]&.to_s,
                metadata:,
              )
            end
          end

          # @return [Hash] the JSON shape: the address's members, `version`
          #   (absent on a cask) and `targets`, then the carried pin's
          #   `source`, `hash` and `metadata` — each only where the pin has one
          sig { returns(JsonHash) }
          def to_json_hash
            carried = { SOURCE => source, HASH => digest, METADATA => metadata }.compact
            address.to_json_hash.merge({ "version" => version }.compact).merge("targets" => targets).merge(carried)
          end
        end

        # What an archive carries for the integrations, apart from what it
        # exports (dev#916): the pins of the groups each target its build
        # `carries:` exports, under those groups. A consumer of the
        # release's exports never reads them; the publisher that installs
        # the archive writes them beside the tree as the sidecar
        # FILE_NAME, and the installed dev builds its needs table from
        # the sidecar (Deps::IntegrationNeeds) — the install is the
        # carrier, and the tool a project's integration shells to is the
        # one dev locked. Placement stays in each export's metadata: a
        # tool held on one host installs on that host alone.
        class CarriedExports
          extend T::Sig
          include Dev::ValueEquality::Derived

          # The sidecar's name, at the root of the installed tree.
          FILE_NAME = "carried-exports.json"

          # The `archives` entry's key.
          KEY = "carries"

          # @return [Hash{Symbol => Array<Export>}] group → the pins carried under it, in carry order
          sig { returns(T::Hash[Symbol, T::Array[Export]]) }
          attr_reader :by_group

          # @param by_group [Hash{Symbol => Array<Export>}]
          sig { params(by_group: T::Hash[Symbol, T::Array[Export]]).void }
          def initialize(by_group = {})
            @by_group = T.let(by_group.transform_values(&:freeze).freeze, T::Hash[Symbol, T::Array[Export]])
            freeze
          end

          class << self
            extend T::Sig

            # Carrying nothing.
            #
            # @return [CarriedExports]
            sig { returns(CarriedExports) }
            def none
              new
            end

            # @param hash [Hash] the `carries` object: group → list of exports
            # @return [CarriedExports]
            # @raise [TypeError, KeyError, ArgumentError] on a malformed shape
            sig { params(hash: JsonHash).returns(CarriedExports) }
            def from_json_hash(hash)
              by_group = hash.to_h do |group, exports|
                raise TypeError, "#{KEY}: #{group}: expected a list" unless exports.is_a?(Array)

                [group.to_sym, exports.map { |entry| Export.from_json_hash(entry) }]
              end
              new(by_group)
            end

            # The sidecar at +path+, as #render wrote it.
            #
            # @param path [Pathname]
            # @return [CarriedExports]
            # @raise [TypeError, KeyError, ArgumentError, JSON::ParserError] on a malformed document
            sig { params(path: Pathname).returns(CarriedExports) }
            def read(path)
              document = JSON.parse(path.read(encoding: "UTF-8"))
              raise TypeError, "#{KEY}: expected an object" unless document.is_a?(Hash)

              from_json_hash(document)
            end
          end

          # @return [Boolean] whether nothing is carried
          sig { returns(T::Boolean) }
          def empty?
            @by_group.values.all?(&:empty?)
          end

          # The carried pins as a lock holds them, each in its group — the
          # needs table's input.
          #
          # @return [Array<Deps::Dependency>] in carry order
          sig { returns(T::Array[Deps::Dependency]) }
          def pins
            @by_group.flat_map do |group, exports|
              exports.map do |export|
                metadata = export.metadata || {}
                Deps::Dependency.new(
                  name: export.address.name,
                  integration: export.address.integration,
                  group:,
                  version: export.version,
                  hash: export.digest,
                  metadata: metadata.reject { |key, _| Deps::Admission::KEYS.include?(key) },
                  source: export.source,
                  admissions: Deps::Admission.deserialize(metadata),
                )
              end
            end
          end

          # @return [Hash] the JSON shape: group → its exports
          sig { returns(JsonHash) }
          def to_json_hash
            @by_group.to_h { |group, exports| [group.to_s, exports.map(&:to_json_hash)] }
          end

          # The sidecar document.
          #
          # @return [String]
          sig { returns(String) }
          def render
            "#{JSON.pretty_generate(to_json_hash)}\n"
          end

          # @return [Array] the members that constitute identity
          sig { override.returns(T::Array[T.anything]) }
          def equality_members
            [@by_group]
          end
        end

        # One archive of the release: which build, the asset's name
        # (`<target>-<version>.<ext>`), its digest and provenance, the
        # pins it exports, the ones it carries, and the ones its build
        # installs at a destination (`deps`: its closure, whole — what a
        # publisher that installs the archive declares beside it, a brew
        # formula's `depends_on` and `resource` blocks).
        class Archive < T::Struct
          extend T::Sig

          # The entry's key for what the build installs.
          DEPS = "deps"

          const :target, Target
          const :name, String
          const :sha256, String
          const :build_id, BuildId
          const :exports, T::Array[Export], default: []
          const :carries, CarriedExports, factory: -> { CarriedExports.none }
          const :deps, T::Array[Export], default: []

          class << self
            extend T::Sig

            # @param hash [Hash] one entry of `archives`; one written before
            #   archives carried `exports` reads as exporting nothing, one
            #   written before they carried `carries` or `deps` as carrying
            #   and installing nothing
            # @param targets [Array<TargetDeclaration>]
            # @return [Archive]
            # @raise [KeyError, TypeError, ArgumentError] on a malformed shape
            sig { params(hash: JsonHash, targets: T::Array[TargetDeclaration]).returns(Archive) }
            def from_json_hash(hash, targets:)
              carries = hash.fetch(CarriedExports::KEY, {})
              raise TypeError, "#{CarriedExports::KEY}: expected an object" unless carries.is_a?(Hash)

              new(
                target: Target.parse(hash.fetch("build").to_s, targets),
                name: hash.fetch("name").to_s,
                sha256: hash.fetch("sha256").to_s,
                build_id: BuildId.new(hash.fetch("build_id").to_s),
                exports: Release.exports_from_json_hash(hash),
                carries: CarriedExports.from_json_hash(carries),
                deps: Release.exports_from_json_hash(hash, key: DEPS),
              )
            end
          end

          # @return [Hash] the JSON shape; `carries` and `deps` only when non-empty
          sig { returns(JsonHash) }
          def to_json_hash
            entry = {
              "build" => target.name, "name" => name, "sha256" => sha256, "build_id" => build_id.to_s,
              "exports" => exports.map(&:to_json_hash),
            }
            entry[CarriedExports::KEY] = carries.to_json_hash unless carries.empty?
            entry[DEPS] = deps.map(&:to_json_hash) unless deps.empty?
            entry
          end
        end

        sig(:final) { override.returns(Stamp) }
        attr_reader :stamp

        # @return [String] the release's tag (`v1.2.0`)
        sig(:final) { returns(String) }
        attr_reader :tag

        # @return [String] the commit the tag points at
        sig(:final) { returns(String) }
        attr_reader :sha

        # @return [Array<Archive>] in release-target order
        sig(:final) { returns(T::Array[Archive]) }
        attr_reader :archives

        sig(:final) { params(stamp: Stamp, tag: String, sha: String, archives: T::Array[Archive]).void }
        def initialize(stamp:, tag:, sha:, archives:)
          @stamp = stamp
          @tag = tag
          @sha = sha
          @archives = T.let(archives.freeze, T::Array[Archive])
          freeze
        end

        class << self
          extend T::Sig

          # The manifest in a release's directory.
          #
          # @param dir [Pathname] where the release's assets were gathered
          # @param targets [Array<TargetDeclaration>] the project's declared targets
          # @return [Release]
          # @raise [MissingManifestError]
          # @raise [MalformedManifestError]
          sig(:final) { params(dir: Pathname, targets: T::Array[TargetDeclaration]).returns(Release) }
          def read(dir, targets:)
            Manifest.read_file(dir / FILE_NAME) { |hash| from_json_hash(hash, targets:) }
          end

          # @param hash [Hash] the parsed document
          # @param targets [Array<TargetDeclaration>]
          # @return [Release]
          # @raise [KeyError, TypeError, ArgumentError] on a malformed shape
          #   (Manifest.read_file maps them)
          sig(:final) { params(hash: JsonHash, targets: T::Array[TargetDeclaration]).returns(Release) }
          def from_json_hash(hash, targets:)
            archives = hash.fetch("archives")
            raise TypeError, "archives: expected a list" unless archives.is_a?(Array)

            new(
              stamp: Stamp.from_json_hash(hash.fetch("stamp")),
              tag: hash.fetch("tag").to_s,
              sha: hash.fetch("sha").to_s,
              archives: archives.map { |entry| Archive.from_json_hash(entry, targets:) },
            )
          end

          # The pins a release exports, read from another project's
          # `release.json` — one dev released, which a consumer's gh row
          # names — without that project's target grammar: the union over
          # its archives, each pin once (two archives of one lock export
          # the same pin at the same version). A document written before
          # archives carried `exports` exports nothing.
          #
          # @param hash [Hash] the parsed document
          # @return [Array<Export>] in archive then export order
          # @raise [KeyError, TypeError, ArgumentError] on a malformed shape
          sig(:final) { params(hash: JsonHash).returns(T::Array[Export]) }
          def exported_pins(hash)
            archives = hash.fetch("archives")
            raise TypeError, "archives: expected a list" unless archives.is_a?(Array)

            archives.flat_map { |entry| exports_from_json_hash(entry) }.uniq(&:address)
          end

          # @param hash [Hash] one entry of `archives`
          # @param key [String] the list to read: `exports`, or `deps`
          # @return [Array<Export>] the list; none when the entry predates the key
          # @raise [KeyError, TypeError, ArgumentError] on a malformed shape
          sig(:final) { params(hash: JsonHash, key: String).returns(T::Array[Export]) }
          def exports_from_json_hash(hash, key: "exports")
            exports = hash.fetch(key, [])
            raise TypeError, "#{key}: expected a list" unless exports.is_a?(Array)

            exports.map { |entry| Export.from_json_hash(entry) }
          end
        end

        sig(:final) { override.returns(String) }
        def file_name
          FILE_NAME
        end

        # The tag is immutable: a release is never stale.
        sig(:final) { override.params(state: GitState).returns(T::Boolean) }
        def current?(state)
          _ = state
          true
        end

        # The release's archive of a build, or nil when the release carries
        # none — what `deploy --release` selects by, as it reads the store
        # by Store#artifact.
        #
        # @param target [Target]
        # @return [Archive, nil]
        sig(:final) { params(target: Target).returns(T.nilable(Archive)) }
        def archive(target)
          @archives.find { |entry| entry.target == target }
        end

        sig(:final) { override.returns(JsonHash) }
        def to_json_hash
          { "stamp" => @stamp.to_json_hash, "tag" => @tag, "sha" => @sha, "archives" => @archives.map(&:to_json_hash) }
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [to_json_hash]
        end
      end

      # `<target>-<version>.release.json`: one build's entry of `release.json`,
      # written by the host that released that build (`dev release
      # <version> <target>`) beside the assets it uploaded. One file per
      # build, so hosts releasing in parallel never write the same one;
      # the cut composes `release.json` from them before publishing, and a
      # unit run again reads its own back to see its work is done. Always
      # current: the tag is immutable.
      class ReleaseFact
        extend T::Sig
        extend T::Helpers
        include Manifest
        final!
        include Dev::ValueEquality::Derived

        EXTENSION = "release.json"

        sig(:final) { override.returns(Stamp) }
        attr_reader :stamp

        # @return [String] the release's tag (`v1.2.0`)
        sig(:final) { returns(String) }
        attr_reader :tag

        # @return [Release::Archive] the build's entry: its asset, digest and build id
        sig(:final) { returns(Release::Archive) }
        attr_reader :archive

        sig(:final) { params(stamp: Stamp, tag: String, archive: Release::Archive).void }
        def initialize(stamp:, tag:, archive:)
          @stamp = stamp
          @tag = tag
          @archive = archive
          freeze
        end

        class << self
          extend T::Sig

          # The fact's file name for a build of a release.
          #
          # @param target [Target]
          # @param tag [ReleaseTag]
          # @return [String] `<target>-<version>.release.json`
          sig(:final) { params(target: Target, tag: ReleaseTag).returns(String) }
          def file_name_for(target, tag)
            "#{target.name}-#{tag.version}.#{EXTENSION}"
          end

          # The fact at a path.
          #
          # @param path [Pathname] the file
          # @param targets [Array<TargetDeclaration>] the project's declared targets
          # @return [ReleaseFact]
          # @raise [MissingManifestError]
          # @raise [MalformedManifestError]
          sig(:final) { params(path: Pathname, targets: T::Array[TargetDeclaration]).returns(ReleaseFact) }
          def read(path, targets:)
            Manifest.read_file(path) { |hash| from_json_hash(hash, targets:) }
          end

          # @param hash [Hash] the parsed document
          # @param targets [Array<TargetDeclaration>]
          # @return [ReleaseFact]
          # @raise [KeyError, TypeError, ArgumentError] on a malformed shape
          #   (Manifest.read_file maps them)
          sig(:final) { params(hash: JsonHash, targets: T::Array[TargetDeclaration]).returns(ReleaseFact) }
          def from_json_hash(hash, targets:)
            archive = hash.fetch("archive")
            raise TypeError, "archive: expected an object" unless archive.is_a?(Hash)

            new(
              stamp: Stamp.from_json_hash(hash.fetch("stamp")),
              tag: hash.fetch("tag").to_s,
              archive: Release::Archive.from_json_hash(archive, targets:),
            )
          end
        end

        sig(:final) { override.returns(String) }
        def file_name
          ReleaseFact.file_name_for(@archive.target, ReleaseTag.new(@tag.delete_prefix(ReleaseTag::PREFIX)))
        end

        # The tag is immutable: a fact is never stale.
        sig(:final) { override.params(state: GitState).returns(T::Boolean) }
        def current?(state)
          _ = state
          true
        end

        sig(:final) { override.returns(JsonHash) }
        def to_json_hash
          { "stamp" => @stamp.to_json_hash, "tag" => @tag, "archive" => @archive.to_json_hash }
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [to_json_hash]
        end
      end
    end
  end
end

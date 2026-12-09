# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/credentials"
require "dev/ui"
require "dev/lifecycle/channel"
require "dev/lifecycle/head_strategy"
require "dev/lifecycle/publisher"
require "dev/lifecycle/receipt"
require "dev/lifecycle/shipment"
require "dev/lifecycle/track"
require_relative "artifact"
require_relative "declaration"
require_relative "declarations"
require_relative "ficsit_client"
require_relative "ficsit_peer"
require_relative "ficsit_stability"
require_relative "ficsit_target"
require_relative "multi_target_plugin"
require_relative "multi_target_plugin_merger"
require_relative "package"
require_relative "package_address"
require_relative "package_version"
require_relative "repository"
require_relative "requirement"

module Dev
  module Deps
    # The ficsit integration's two sides over one API — ficsit.app, the
    # Satisfactory Mod Repository (SMR), through its GraphQL endpoint
    # (FicsitClient).
    #
    # **Read side** (Repository#find): a mod_reference's published
    # versions, each with its targets, integrity hashes and transitive mod
    # dependencies. The read side also answers the install: where one
    # locked target's zip is today (#download_url), asked by mod id and
    # version so the lock never carries a URL — SMR's download path and
    # its opaque version ids are SMR's to rotate (dev#835).
    #
    # Write side (Lifecycle::Publisher#publish, the `ficsit` channel): the
    # shipments `deploy` selected are per-target
    # Alpakit zips (one per build, `packager: as-is`); the publisher merges
    # them into SMR's multi-target zip (MultiTargetPluginMerger) — its
    # `.uplugin` declaring, as `Plugins` references, the mod's peers: the
    # ficsit pins the shipments export (FicsitPeer, from each shipment's
    # exports — this host's lock for a store artifact, `release.json` for
    # a release's) — finds the mod by the reference the plugins carry, and
    # uploads the zip as one new version through SMR's chunked upload —
    # `createVersion`, ten megabyte `uploadVersionPart`s,
    # `finalizeCreateVersion` with the stability the track decides
    # (FicsitStability: testing → beta, live → release) — then waits for
    # SMR to process it and reports the version it made. The credential is
    # the user's API key, `dev cred get ficsit api_key` (or
    # `FICSIT_API_KEY`); nothing in dev.yml names the mod — the `.uplugin`
    # does — and nothing names its dependencies: the lock does.
    #
    # The channel's head is derived: SMR keeps a mod's versions, ordered by
    # their `SemVersion`, and no pointer a publisher moves — the mod
    # manager installs the greatest release-stability version — so a
    # deploy moves the head by uploading a greater version.
    class FicsitRepository < Repository
      extend T::Sig
      include Lifecycle::Publisher

      class ModNotFoundError < PackageNotFoundError; end

      # The mod no longer publishes the version the lock pins.
      class VersionNotPublishedError < RuntimeError; end

      # The version no longer publishes the target the lock pins.
      class TargetNotPublishedError < RuntimeError; end

      # SMR answered `false` to a part or to the finalization without an
      # error of its own.
      class UploadRefusedError < RuntimeError; end

      # SMR did not finish processing the upload within the wait.
      class ProcessingTimedOutError < RuntimeError; end

      CHANNEL = "ficsit"

      # The pin fact the install asks a download by, beside the version:
      # SMR's id of the mod, stamped on every version at find.
      MOD_ID = "mod_id"

      # The chunk SMR's own frontend sends (`chunked-upload.ts`), and the
      # ceiling its part limit (100) leaves under the 1 GB archive limit.
      PART_SIZE = 10_000_000

      # How long `publish` waits for SMR to process the upload — the
      # frontend's own schedule.
      POLL_ATTEMPTS = 60
      POLL_INTERVAL_SECONDS = 10

      VERSIONS_QUERY = <<~GRAPHQL
        query GetMod($modReference: ModReference!) {
          getModByReference(modReference: $modReference) {
            id
            name
            mod_reference
            versions(filter: { limit: 100, order_by: created_at, order: desc }) {
              id
              version
              game_version
              targets {
                targetName
                hash
                size
                link
              }
              dependencies {
                mod_id
                condition
                optional
              }
            }
          }
        }
      GRAPHQL

      MOD_ID_QUERY = <<~GRAPHQL
        query GetModId($modReference: ModReference!) {
          getModByReference(modReference: $modReference) { id }
        }
      GRAPHQL

      # One version's download links, by the mod id and version the pin
      # carries: what an install asks, narrower than VERSIONS_QUERY's
      # hundred versions.
      DOWNLOAD_QUERY = <<~GRAPHQL
        query GetVersionDownload($modId: ModID!, $version: String!) {
          getMod(modId: $modId) {
            version(version: $version) {
              id
              targets {
                targetName
                link
              }
            }
          }
        }
      GRAPHQL

      CREATE_VERSION_MUTATION = <<~GRAPHQL
        mutation CreateVersion($modId: ModID!) {
          createVersion(modId: $modId)
        }
      GRAPHQL

      UPLOAD_PART_MUTATION = <<~GRAPHQL
        mutation UploadVersionPart($modId: ModID!, $versionId: VersionID!, $part: Int!, $file: Upload!) {
          uploadVersionPart(modId: $modId, versionId: $versionId, part: $part, file: $file)
        }
      GRAPHQL

      FINALIZE_MUTATION = <<~GRAPHQL
        mutation FinalizeCreateVersion($modId: ModID!, $versionId: VersionID!, $version: NewVersion!) {
          finalizeCreateVersion(modId: $modId, versionId: $versionId, version: $version)
        }
      GRAPHQL

      UPLOAD_STATE_QUERY = <<~GRAPHQL
        query CheckVersionUploadState($modId: ModID!, $versionId: VersionID!) {
          checkVersionUploadState(modId: $modId, versionId: $versionId) {
            auto_approved
            version { id version }
          }
        }
      GRAPHQL

      ApiKeySource = T.type_alias { T.proc.returns(String) }
      Sleeper = T.type_alias { T.proc.params(seconds: Integer).void }

      # Where a user makes the channel's credential, the API key.
      API_KEY_URL = "https://ficsit.app/settings"

      # What SMR made of an upload once processed (`CreateVersionResponse`).
      class PublishedVersion < T::Struct
        extend T::Sig

        const :id, String
        const :version, String
        const :auto_approved, T::Boolean

        sig { returns(String) }
        def to_s
          "version #{version} (#{id}), #{auto_approved ? "auto-approved" : "awaiting approval"}"
        end
      end

      # How the processing wait sleeps when nothing substitutes it: really.
      DEFAULT_SLEEPER = T.let(->(seconds) { Kernel.sleep(seconds) }, Sleeper)

      # @param client [FicsitClient] the API boundary
      # @param merger [MultiTargetPluginMerger] makes the multi-target zip
      # @param api_key [Proc, nil] resolves the API key when a publish needs
      #   it; nil is the channel's credential — the key a user makes on
      #   ficsit.app's settings page, stored once with `dev cred` or set in
      #   the env — onboarded at `ui` the first time
      # @param sleeper [Proc] how the processing wait sleeps (injectable for tests)
      # @param part_size [Integer] bytes per upload part (tests lower it to exercise the chunking)
      # @param ui [Ui] the terminal a first-time API key is onboarded at
      sig do
        params(ui: Ui, client: FicsitClient, merger: MultiTargetPluginMerger, api_key: T.nilable(ApiKeySource), sleeper: Sleeper,
          part_size: Integer).void
      end
      def initialize(ui:, client: FicsitClient.new, merger: MultiTargetPluginMerger.new, api_key: nil,
                     sleeper: DEFAULT_SLEEPER, part_size: PART_SIZE)
        super()
        @client = client
        @merger = merger
        @api_key = T.let(api_key || credential_api_key(ui), ApiKeySource)
        @sleeper = sleeper
        @part_size = part_size
      end

      # Report a mod's published versions from ficsit.app.
      #
      # Each version carries its SMR targets as platforms, each target's
      # download as an Artifact (dev-enforced integrity: the SHA256 the API
      # publishes), each target's name in dev's grammar (FicsitTarget's
      # table: `SML-win64`, `SML-server-linux64`) as the version's targets,
      # its required mods as a Resolved declarations claim, and the mod
      # facts FicsitIntegration reads (mod_id, game_version). Which targets
      # the pin describes is not this universe's business: the Resolver
      # projects the declared platforms against the chosen version's
      # artifacts at mint.
      #
      # @param id [PackageAddress] name is the mod_reference
      # @return [Package]
      # @raise [ModNotFoundError] if the mod_reference doesn't exist on ficsit.app
      # @raise [UnknownFicsitTargetError] if SMR reports a target outside its own set
      # @raise [FicsitClient::ApiError] if the GraphQL request fails
      sig { override.params(id: PackageAddress).returns(Package) }
      def find(id)
        mod_data = query_mod(VERSIONS_QUERY, id.name)
        versions = (mod_data["versions"] || []).map do |version_data|
          package_version(id.name, mod_data, version_data)
        end

        Package.new(id: id, versions: versions)
      end

      # Where ficsit.app serves one target's zip of one published version
      # today. Asked at install by the facts the pin carries — the mod's
      # id, the version, the target — so the lock records identity and
      # integrity alone and the URL is read when the bytes are wanted.
      #
      # @param mod_id [String] SMR's mod id, the pin's `mod_id`
      # @param version [String] the locked version (e.g. "3.12.1")
      # @param target [FicsitTarget] the target the zip is built for
      # @return [String] absolute https URL
      # @raise [ModNotFoundError] no mod on ficsit.app has that id
      # @raise [VersionNotPublishedError] the mod no longer publishes that version
      # @raise [TargetNotPublishedError] the version no longer publishes that target
      # @raise [FicsitClient::ApiError] if the GraphQL request fails
      sig { params(mod_id: String, version: String, target: FicsitTarget).returns(String) }
      def download_url(mod_id:, version:, target:)
        mod_data = @client.query(DOWNLOAD_QUERY, { modId: mod_id, version: })["getMod"]
        raise ModNotFoundError, "mod #{mod_id} not found on ficsit.app" if mod_data.nil?

        version_data = mod_data["version"]
        raise VersionNotPublishedError, "mod #{mod_id} publishes no version #{version} on ficsit.app" if version_data.nil?

        target_data = (version_data["targets"] || []).find { |t| t["targetName"] == target.serialize }
        if target_data.nil?
          raise TargetNotPublishedError, "mod #{mod_id} #{version} publishes no #{target} target on ficsit.app"
        end

        absolute_link(version_data, target_data)
      end

      # Ship the selected per-target zips as one new version of their mod,
      # its descriptor declaring the peers the shipments export.
      #
      # @param shipments [Array<Lifecycle::Shipment>] one Alpakit per-target zip each
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track] decides the stability
      # @param scratch [Pathname] where the merge happens; created here
      # @return [Lifecycle::Receipt] the mod, its peers, the version SMR made and its stability
      # @raise [FicsitPeer::ConflictingVersionsError] the shipments export one mod at two versions
      # @raise [MultiTargetPluginMerger::ConflictingFileError] and the merger's other errors
      # @raise [ModNotFoundError] no mod on ficsit.app has the plugins' reference
      # @raise [UploadRefusedError]
      # @raise [ProcessingTimedOutError]
      # @raise [FicsitClient::ApiError] SMR's refusal, in its words
      # @raise [Credentials::MissingCredentialError] no API key and no terminal to ask on
      sig do
        override.params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track, scratch: Pathname)
          .returns(Lifecycle::Receipt)
      end
      def publish(shipments, channel:, track:, scratch:)
        scratch.mkpath
        peers = FicsitPeer.of_exports(shipments.flat_map(&:exports))
        plugin = @merger.merge(shipments.map(&:archive), peers:, scratch:)
        token = @api_key.call
        mod_id = query_mod(MOD_ID_QUERY, plugin.mod_reference, token:).fetch("id")
        stability = FicsitStability.for_track(track)

        upload_id = create_version(mod_id, token)
        upload_parts(plugin, mod_id, upload_id, token)
        finalize(mod_id, upload_id, stability, changelog(shipments, channel, track), token)
        published = await_processing(plugin, mod_id, upload_id, token)

        Lifecycle::Receipt.new(summary: "ficsit: #{plugin} → #{stability}, #{published}")
      end

      # Derived: SMR has versions and no pointer.
      sig { override.returns(Lifecycle::HeadStrategy) }
      def head_strategy
        Lifecycle::HeadStrategy::Derived
      end

      # An archive: SMR takes the mod's zip.
      sig { override.returns(T.nilable(T::Array[Lifecycle::ArtifactKind])) }
      def takes
        [Lifecycle::ArtifactKind::Archive]
      end

      # The declaration as `dev help` renders it.
      sig { returns(String) }
      def to_s
        CHANNEL
      end

      private

      # The channel's credential as a source: resolved when a publish needs
      # it, never at construction (the read side builds this class too, and
      # a `find` must not prompt for a publisher's key).
      #
      # @param ui [Ui] the terminal a first-time key is onboarded at
      # @return [Proc]
      sig { params(ui: Ui).returns(ApiKeySource) }
      def credential_api_key(ui)
        lambda do
          Credentials.resolve(
            namespace: CHANNEL, key: "api_key", env_var: "FICSIT_API_KEY",
            prompt_label: "ficsit.app API key", create_url: API_KEY_URL, ui: ui,
          )
        end
      end

      # Map one GraphQL version object to a PackageVersion: universe facts
      # only, unconditional — nothing here depends on who asked. The
      # version's targets are named for the mod as the project names it:
      # its pin's name is the first segment of each.
      #
      # @param mod_reference [String] the mod as the declaration names it
      # @param mod_data [Hash] the mod object (for mod_id)
      # @param version_data [Hash] one version object
      # @return [PackageVersion]
      # @raise [UnknownFicsitTargetError] if a `targetName` is outside SMR's set
      sig do
        params(
          mod_reference: String,
          mod_data: T::Hash[String, T.untyped],
          version_data: T::Hash[String, T.untyped],
        ).returns(PackageVersion)
      end
      def package_version(mod_reference, mod_data, version_data)
        targets = version_data["targets"] || []

        PackageVersion.new(
          version: version_data["version"],
          # SMR serves a published version's files unchanged, so the version
          # is the exact reference a download takes.
          source: version_data["version"],
          platforms: targets.map { |t| t["targetName"] },
          artifacts: targets.to_h do |t|
            [t["targetName"], Artifact.new(uri: absolute_link(version_data, t), digest: "SHA256=#{t["hash"]}")]
          end,
          targets: targets.to_h do |t|
            [FicsitTarget.parse(t["targetName"]).dependency_target(mod_reference).name, t["targetName"]]
          end,
          declarations: Declarations::Resolved.new(
            (version_data["dependencies"] || [])
              .reject { |d| d["optional"] }
              .map { |d| edge_declaration(d) },
          ),
          metadata: {
            MOD_ID => mod_data["id"],
            "game_version" => version_data["game_version"],
          },
        )
      end

      # Normalize a ficsit dependency edge into a Declaration: the raw
      # "condition" (a semver range, possibly absent — SMR writes the
      # grammar dev's requirement reads) becomes dev's requirement here,
      # at the boundary. The integration is stamped by this repository:
      # ficsit mods require ficsit mods.
      #
      # @param dependency_data [Hash] one GraphQL dependency object
      # @return [Declaration]
      # @raise [Requirement::ParseError] if the condition is not a semver range
      sig { params(dependency_data: T::Hash[String, T.untyped]).returns(Declaration) }
      def edge_declaration(dependency_data)
        requirement = Requirement.parse(dependency_data["condition"])
        Declaration.new(name: dependency_data["mod_id"], integration: :ficsit, requirement: requirement)
      end

      # The absolute download URL of a target, from the version and target
      # objects SMR answered. ficsit returns a relative "link" (e.g.
      # "/v1/version/<id>/<target>/download"); fall back to the same REST
      # shape if the field is ever absent.
      #
      # @param version_data [Hash] a version object carrying `id`
      # @param target_data [Hash] one of its target objects
      # @return [String] absolute https URL
      sig do
        params(
          version_data: T::Hash[String, T.untyped],
          target_data: T::Hash[String, T.untyped],
        ).returns(String)
      end
      def absolute_link(version_data, target_data)
        link = target_data["link"]
        return "#{FicsitClient::HOST}#{link}" if link && !link.empty? && link.start_with?("/")
        return link if link && link.start_with?("http")

        "#{FicsitClient::HOST}/v1/version/#{version_data["id"]}/#{target_data["targetName"]}/download"
      end

      # Query ficsit.app for a mod by its mod_reference.
      #
      # @param document [String] a query over `getModByReference`
      # @param mod_reference [String] mod reference (e.g. "SML", "AreaActions")
      # @param token [String, nil] the API key, for the write side's calls
      # @return [Hash] the mod object
      # @raise [ModNotFoundError] if the mod is not found
      # @raise [FicsitClient::ApiError]
      sig { params(document: String, mod_reference: String, token: T.nilable(String)).returns(T::Hash[String, T.untyped]) }
      def query_mod(document, mod_reference, token: nil)
        mod_data = @client.query(document, { modReference: mod_reference }, token:)["getModByReference"]
        raise ModNotFoundError, "mod #{mod_reference} not found on ficsit.app" if mod_data.nil?

        mod_data
      end

      # Open an upload: SMR answers with the id the parts and the
      # finalization refer to, which becomes the version's id.
      #
      # @param mod_id [String]
      # @param token [String]
      # @return [String] the upload id
      # @raise [FicsitClient::ApiError] the mod is not approved, or lacks a disclosure SMR requires
      sig { params(mod_id: String, token: String).returns(String) }
      def create_version(mod_id, token)
        @client.query(CREATE_VERSION_MUTATION, { modId: mod_id }, token:).fetch("createVersion")
      end

      # Send the zip in parts numbered from 1.
      #
      # @param plugin [MultiTargetPlugin]
      # @param mod_id [String]
      # @param upload_id [String]
      # @param token [String]
      # @raise [UploadRefusedError]
      sig { params(plugin: MultiTargetPlugin, mod_id: String, upload_id: String, token: String).void }
      def upload_parts(plugin, mod_id, upload_id, token)
        plugin.archive.open("rb") do |file|
          part = 1
          while (chunk = file.read(@part_size))
            variables = { modId: mod_id, versionId: upload_id, part: }
            accepted = @client.upload(UPLOAD_PART_MUTATION, variables, file: chunk, filename: plugin.archive.basename.to_s, token:)
            raise UploadRefusedError, "ficsit.app refused part #{part} of #{plugin.archive.basename}" unless accepted.fetch("uploadVersionPart")

            part += 1
          end
        end
      end

      # Close the upload: SMR validates and splits the zip asynchronously
      # from here.
      #
      # @param mod_id [String]
      # @param upload_id [String]
      # @param stability [FicsitStability]
      # @param changelog [String]
      # @param token [String]
      # @raise [UploadRefusedError]
      sig { params(mod_id: String, upload_id: String, stability: FicsitStability, changelog: String, token: String).void }
      def finalize(mod_id, upload_id, stability, changelog, token)
        variables = { modId: mod_id, versionId: upload_id, version: { changelog:, stability: stability.serialize } }
        accepted = @client.query(FINALIZE_MUTATION, variables, token:).fetch("finalizeCreateVersion")
        raise UploadRefusedError, "ficsit.app refused to finalize upload #{upload_id}" unless accepted
      end

      # Poll until SMR has processed the upload into a version. A failure in
      # processing (a `.uplugin` that does not match, a version that exists)
      # comes back as a GraphQL error and is raised in SMR's words.
      #
      # @param plugin [MultiTargetPlugin]
      # @param mod_id [String]
      # @param upload_id [String]
      # @param token [String]
      # @return [PublishedVersion]
      # @raise [ProcessingTimedOutError]
      # @raise [FicsitClient::ApiError]
      sig { params(plugin: MultiTargetPlugin, mod_id: String, upload_id: String, token: String).returns(PublishedVersion) }
      def await_processing(plugin, mod_id, upload_id, token)
        POLL_ATTEMPTS.times do |attempt|
          @sleeper.call(POLL_INTERVAL_SECONDS) if attempt.positive?
          state = @client.query(UPLOAD_STATE_QUERY, { modId: mod_id, versionId: upload_id }, token:)["checkVersionUploadState"]
          version = state && state["version"]
          next unless version && version["id"]

          return PublishedVersion.new(id: version["id"], version: version["version"], auto_approved: state.fetch("auto_approved"))
        end

        raise ProcessingTimedOutError,
          "ficsit.app did not finish processing #{plugin.mod_reference}'s upload within #{POLL_ATTEMPTS * POLL_INTERVAL_SECONDS}s — " \
            "check the mod's versions page before deploying again"
      end

      # What SMR shows under the version: the one thing a publisher knows
      # that the plugin does not say — which builds, from where.
      #
      # @param shipments [Array<Lifecycle::Shipment>]
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track]
      # @return [String]
      sig { params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track).returns(String) }
      def changelog(shipments, channel, track)
        ["dev deploy #{channel} (#{track} track)", *shipments.map { |shipment| "- #{shipment}" }].join("\n")
      end
    end
  end
end

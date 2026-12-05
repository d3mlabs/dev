# typed: strict
# frozen_string_literal: true

require "digest"
require "json"
require "uri"

require_relative "../gh_auth"
require_relative "../http_client"
require_relative "image_ref"
require_relative "package"
require_relative "package_address"
require_relative "package_version"
require_relative "repository"

module Dev
  module Deps
    # The floor of an `image` block: a tagged image in a container
    # registry, resolved to the digest the registry serves for the tag.
    #
    # The url model, because a tag names one artifact: the coordinate is
    # the whole reference (ImageRef — `ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3`),
    # find returns the tag as the single version, and its digest — the
    # registry's `Docker-Content-Digest` for the manifest — is what the pull
    # by digest verifies. Platforms are facts beside it: the index's entries,
    # or the lone manifest's config `os/architecture`.
    #
    # Registry HTTP, not the engine: `dev deps update` resolves a floor with
    # no daemon running and on a host that has none. The credential is the
    # host's gh token (GhAuth) — the floor lives in GHCR under the org, and a
    # consumer may be outside it, so a workflow token cannot be granted; the
    # Bearer challenge is answered with Basic `login:token` at the realm the
    # registry names, which is the distribution-spec dance every registry
    # speaks.
    class OciRepository < Repository
      extend T::Sig

      # The registry refused the token after the challenge was answered.
      class AccessDeniedError < StandardError; end

      # Any other non-success from the registry.
      class RegistryError < StandardError; end

      # What the registry says a floor is made of: one manifest or an index.
      MANIFEST_MEDIA_TYPES = T.let(
        [
          "application/vnd.oci.image.index.v1+json",
          "application/vnd.docker.distribution.manifest.list.v2+json",
          "application/vnd.oci.image.manifest.v1+json",
          "application/vnd.docker.distribution.manifest.v2+json",
        ].freeze,
        T::Array[String],
      )

      INDEX_MEDIA_TYPES = T.let(
        [
          "application/vnd.oci.image.index.v1+json",
          "application/vnd.docker.distribution.manifest.list.v2+json",
        ].freeze,
        T::Array[String],
      )

      # Attestation manifests ride an index under this pseudo-platform.
      UNKNOWN_PLATFORM = "unknown/unknown"

      # One registry response: what the HTTP client answers a GET with.
      Response = Dev::HttpClient::Response

      # @param auth [Dev::GhAuth] the token the challenge is answered with
      # @param http [Dev::HttpClient] the GETs to the registry and, redirected, to its storage
      sig { params(auth: Dev::GhAuth, http: Dev::HttpClient).void }
      def initialize(auth: Dev::GhAuth.new, http: Dev::HttpClient.new)
        super()
        @auth = auth
        @http = http
      end

      # @param id [PackageAddress] its coordinate is the ImageRef
      # @return [Package] the tag as one version: digest, `from`, `platforms`
      # @raise [PackageNotFoundError, AccessDeniedError, RegistryError]
      sig { override.params(id: PackageAddress).returns(Package) }
      def find(id)
        ref = T.cast(id.coordinate, ImageRef)
        manifest, bearer = fetch_manifest(ref)
        digest = manifest.headers["docker-content-digest"] || "sha256:#{Digest::SHA256.hexdigest(manifest.body)}"

        Package.new(
          id: id,
          versions: [
            PackageVersion.new(
              version: ref.tag,
              digest: "SHA256=#{digest.delete_prefix("sha256:")}",
              # The digest is the registry's own exact reference: a pull
              # by it returns this manifest whatever the tag points at later.
              source: digest,
              metadata: { "from" => ref.path, "platforms" => platforms(ref, manifest, bearer) },
            ),
          ],
        )
      end

      # @param pin [Dependency] an image pin: its floor's path in `from`, the tag as its version
      # @return [PackageAddress] the ImageRef the declaration named
      sig { override.params(pin: Dependency).returns(PackageAddress) }
      def address_of(pin)
        host, repository = pin.metadata.fetch("from").to_s.split("/", 2)
        ref = ImageRef.new(host: host.to_s, repository: repository.to_s, tag: pin.version.to_s)
        PackageAddress.new(integration: pin.integration, name: pin.name, coordinate: ref)
      end

      private

      # @param ref [ImageRef]
      # @return [String] the distribution-spec URL of the tag's manifest
      sig { params(ref: ImageRef).returns(String) }
      def manifest_url(ref)
        "https://#{ref.host}/v2/#{ref.repository}/manifests/#{ref.tag}"
      end

      # @param ref [ImageRef]
      # @param digest [String]
      # @return [String] the distribution-spec URL of a blob of the repository
      sig { params(ref: ImageRef, digest: String).returns(String) }
      def blob_url(ref, digest)
        "https://#{ref.host}/v2/#{ref.repository}/blobs/#{digest}"
      end

      # The manifest, answering one Bearer challenge on the way.
      #
      # @param ref [ImageRef]
      # @return [Array(Response, String | nil)] the manifest and the bearer token used, if any
      sig { params(ref: ImageRef).returns([Response, T.nilable(String)]) }
      def fetch_manifest(ref)
        accept = { "Accept" => MANIFEST_MEDIA_TYPES.join(", ") }
        response = @http.get(manifest_url(ref), headers: accept)
        bearer = T.let(nil, T.nilable(String))
        if response.code == 401 && (challenge = response.headers["www-authenticate"])
          bearer = token_for(challenge)
          response = @http.get(manifest_url(ref), headers: accept.merge("Authorization" => "Bearer #{bearer}"))
        end
        check!(response, ref)
        [response, bearer]
      end

      # Trade gh's token for the registry's bearer token at the realm the
      # challenge names, for the scope it names.
      #
      # @param challenge [String] the WWW-Authenticate header
      # @return [String] the bearer token
      sig { params(challenge: String).returns(String) }
      def token_for(challenge)
        params = T.let({}, T::Hash[String, String])
        challenge.scan(/(\w+)="([^"]*)"/) { |key, value| params[key] = value }
        realm = params["realm"]
        raise RegistryError, "registry challenge names no realm: #{challenge}" if realm.nil?

        query = URI.encode_www_form(params.slice("scope", "service").sort)
        basic = ["#{@auth.login}:#{@auth.token}"].pack("m0")
        response = @http.get("#{realm}?#{query}", headers: { "Authorization" => "Basic #{basic}" })
        raise AccessDeniedError, denied_message unless response.code == 200

        JSON.parse(response.body).fetch("token") { raise RegistryError, "token endpoint returned no token: #{realm}" }
      end

      # The platforms the floor publishes: an index lists them; a lone
      # manifest's config names its one.
      #
      # @param ref [ImageRef]
      # @param manifest [Response]
      # @param bearer [String, nil] the session's token, reused for the config blob
      # @return [Array<String>] docker platform strings, `os/arch[/variant]`
      sig { params(ref: ImageRef, manifest: Response, bearer: T.nilable(String)).returns(T::Array[String]) }
      def platforms(ref, manifest, bearer)
        document = JSON.parse(manifest.body)
        if INDEX_MEDIA_TYPES.include?(document["mediaType"]) || document.key?("manifests")
          return Array(document["manifests"]).filter_map { |entry| platform_string(entry["platform"]) }
            .reject { |platform| platform.start_with?(UNKNOWN_PLATFORM) }
        end

        config_digest = document.dig("config", "digest") or raise RegistryError, "manifest names no config: #{manifest_url(ref)}"
        headers = bearer ? { "Authorization" => "Bearer #{bearer}" } : {}
        config = @http.get(blob_url(ref, config_digest), headers: headers)
        check!(config, ref)
        [T.must(platform_string(JSON.parse(config.body)))]
      end

      # @param platform [Hash, nil] `{ "os", "architecture", "variant"? }`
      # @return [String, nil]
      sig { params(platform: T.nilable(T::Hash[String, T.untyped])).returns(T.nilable(String)) }
      def platform_string(platform)
        return nil unless platform && platform["os"] && platform["architecture"]

        [platform["os"], platform["architecture"], platform["variant"]].compact.join("/")
      end

      # @param response [Response]
      # @param ref [ImageRef]
      # @raise [PackageNotFoundError, AccessDeniedError, RegistryError]
      sig { params(response: Response, ref: ImageRef).void }
      def check!(response, ref)
        case response.code
        when 200 then nil
        when 404 then raise PackageNotFoundError, "#{ref.path}:#{ref.tag} — the registry has no such tag"
        when 401, 403 then raise AccessDeniedError, denied_message
        else raise RegistryError, "#{manifest_url(ref)} answered HTTP #{response.code}: #{response.body.strip}"
        end
      end

      sig { returns(String) }
      def denied_message
        "the registry refused gh's token — it needs #{Dev::GhAuth::READ_PACKAGES} on the floor's package " \
          "(run: gh auth refresh -s #{Dev::GhAuth::READ_PACKAGES}, and ask for access if the package is not yours)"
      end
    end
  end
end

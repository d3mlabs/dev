# typed: strict
# frozen_string_literal: true

require "digest"
require "shellwords"

require "dev/deps/dependency"
require "dev/lifecycle/platform"
require "dev/platform"

module Dev
  # A project's environment image as the lock describes it: the
  # floor pinned by digest, the platform, the apt set — and what dev makes
  # of them: the Dockerfile it builds, and the content digest that is the
  # image's identity.
  #
  # Pure. The digest is the SHA-256 of the generated Dockerfile text, so it
  # covers the floor's digest, the platform, the sorted apt set and dev's
  # own template — a change to what dev bakes in re-mints every image, as
  # it should. The text carries no digest itself (the marker's value arrives
  # as a build arg), so the identity has one definition. The same 64 hex are
  # the registry tag, the lock's `digest`, the marker's `digest=` inside the
  # image: every compare, the host rule included, is equality.
  #
  # The platform is the environment's — where a build runs, the OS a
  # container of the image executes (#executes?) — and the floor's: its
  # one platform, or LINUX_PLATFORM out of a manifest list, since dev's
  # one Linux platform is x86_64. It is a fact of the base, not the author
  # (the block's `platform` line is retired), read from the registry at
  # `dev deps update` and recorded in the lock. What the image can
  # *produce* is nothing it declares: that is the project's claim, made by
  # placing a target in it with the rows it needs, and proven by the build.
  #
  # The pin also carries the container's shape — `persist`, `volumes`,
  # `run_env` — read here for whoever runs the image; none of it is image
  # content, so none of it is in the Dockerfile or the digest.
  #
  # The lock stores the resolved platform and the digest (ImageIntegration
  # stamps them at `dev deps update` via with_lock_facts) and from_pin
  # checks the digest: a dev whose template differs from the one that
  # locked refuses with the re-lock to run, so the re-mint is a reviewed
  # lock diff and never a silent rebuild.
  class EnvironmentImage
    extend T::Sig

    # The floor publishes several platforms, none dev's Linux one; or the
    # lock records a platform the floor no longer publishes.
    class PlatformError < StandardError; end

    # The lock's `digest` is not what this dev computes for the entry: the
    # entry was locked by a dev with another template.
    class StaleDigestError < StandardError; end

    # The floor contract dev's template relies on (build-base): the
    # unprivileged user builds run as, and Linuxbrew's fixed prefix, a
    # named volume at run time.
    FLOOR_USER = "builder"
    LINUXBREW_PREFIX = "/home/linuxbrew/.linuxbrew"

    # The docker platform of dev's one Linux build platform
    # (Lifecycle::Platform::Linux64 is x86_64): what a multi-platform floor
    # resolves to.
    LINUX_PLATFORM = "linux/amd64"

    # The lock metadata key the platform lives under: recorded at `dev
    # deps update` from the floor's (a pin written under the retired
    # `platform` line carries what the author wrote there, until relocked).
    PLATFORM_KEY = "platform"

    # The lock metadata key the floor's published platforms live under:
    # what PLATFORM_KEY is resolved from and checked against.
    PLATFORMS_KEY = "platforms"

    # The file a host or container carries to say which environment it is
    # (the host rule compares it to the lock): `name=…\ndigest=…\n`.
    MARKER_PATH = "/etc/dev/environment"

    # The one placement that is no image — dev.yml's `environment: host`,
    # "wherever dev itself runs" — so no image may bear
    # the name.
    HOST = "host"

    # The build arg the marker's digest arrives through.
    DIGEST_BUILD_ARG = "DEV_ENVIRONMENT_DIGEST"

    # The lock metadata key the stored digest lives under.
    DIGEST_KEY = "digest"

    # How many hex of the digest a container name or a log line shows.
    SHORT_DIGEST_LENGTH = 12

    sig { returns(String) }
    attr_reader :name

    # @return [String] the floor, `<registry>/<repository>`
    sig { returns(String) }
    attr_reader :from

    # @return [String] the floor's manifest digest, 64 hex
    sig { returns(String) }
    attr_reader :from_digest

    # @return [String] docker platform, `os/arch[/variant]`
    sig { returns(String) }
    attr_reader :platform

    # @return [Array<String>] sorted, unique Debian package names
    sig { returns(T::Array[String]) }
    attr_reader :apt

    # @return [String] the registry prefix the image publishes under
    sig { returns(String) }
    attr_reader :registry

    # @return [Boolean] whether commands share one long-lived container
    sig { returns(T::Boolean) }
    attr_reader :persist

    # @return [Array<String>] `docker run -v` specs, as declared
    sig { returns(T::Array[String]) }
    attr_reader :volumes

    # @return [Hash{String => String}] `docker run -e` names → credential references
    sig { returns(T::Hash[String, String]) }
    attr_reader :run_env

    class << self
      extend T::Sig

      # Read an image off its lock pin: the platform the lock records,
      # checked against what the floor publishes; a pin not yet stamped
      # (the resolver's, before ImageIntegration#lock) resolves it from the
      # floor's `platforms` here.
      #
      # @param pin [Dev::Deps::Dependency] an `:image` pin
      # @return [EnvironmentImage]
      # @raise [PlatformError, StaleDigestError]
      sig { params(pin: Dev::Deps::Dependency).returns(EnvironmentImage) }
      def from_pin(pin)
        metadata = pin.metadata
        image = new(
          name: pin.name,
          from: metadata.fetch("from"),
          from_digest: pin.hash.to_s.delete_prefix("SHA256="),
          platform: resolve_platform(pin.name, metadata[PLATFORM_KEY], Array(metadata[PLATFORMS_KEY])),
          apt: Array(metadata["apt"]).map(&:to_s),
          registry: metadata.fetch("registry"),
          persist: metadata["persist"] == true,
          volumes: Array(metadata["volumes"]).map(&:to_s),
          run_env: (metadata["run_env"] || {}).to_h { |k, v| [k.to_s, v.to_s] },
        )
        stored = metadata[DIGEST_KEY]
        if stored && stored != image.digest
          raise StaleDigestError,
            "image #{pin.name} was locked by another dev (digest #{stored[0, SHORT_DIGEST_LENGTH]}, " \
              "this dev computes #{image.short_digest}) — run: dev deps update"
        end
        image
      end

      # A docker platform (`linux/arm64/v8`) as dev's key (`linux-arm64`):
      # the variant is docker's, dev's keys have none.
      #
      # @param docker_platform [String]
      # @return [String]
      sig { params(docker_platform: String).returns(String) }
      def dev_platform_of(docker_platform)
        Platform.from_docker(docker_platform.split("/").take(2).join("/"))
      end

      private

      # The image's platform: what the lock recorded, when it did (checked
      # against what the floor publishes — a floor that dropped it is a
      # relock), else the floor's — its one platform, or LINUX_PLATFORM out
      # of a manifest list.
      #
      # @param name [String]
      # @param recorded [String, nil] the lock's `platform`
      # @param published [Array<String>] the floor's platforms
      # @return [String]
      # @raise [PlatformError]
      sig { params(name: String, recorded: T.nilable(String), published: T::Array[String]).returns(String) }
      def resolve_platform(name, recorded, published)
        if recorded.nil?
          return T.must(published.first) if published.size == 1
          return LINUX_PLATFORM if published.include?(LINUX_PLATFORM)

          raise PlatformError,
            "image #{name}: the floor publishes #{published.size} platforms (#{published.join(", ")}), " \
              "none of them #{LINUX_PLATFORM}, dev's Linux platform — build from a floor that publishes #{LINUX_PLATFORM}"
        end
        unless published.empty? || published.include?(recorded)
          raise PlatformError,
            "image #{name}: the lock records platform #{recorded}, which the floor does not publish " \
              "(#{published.join(", ")}) — run: dev deps update"
        end

        recorded
      end
    end

    sig do
      params(
        name: String, from: String, from_digest: String, platform: String, apt: T::Array[String], registry: String,
        persist: T::Boolean, volumes: T::Array[String], run_env: T::Hash[String, String],
      ).void
    end
    def initialize(name:, from:, from_digest:, platform:, apt:, registry:, persist: false, volumes: [], run_env: {})
      @name = name
      @from = from
      @from_digest = from_digest
      @platform = platform
      @apt = T.let(apt.sort.uniq.freeze, T::Array[String])
      @registry = registry
      @persist = persist
      @volumes = T.let(volumes.dup.freeze, T::Array[String])
      @run_env = T.let(run_env.dup.freeze, T::Hash[String, String])
    end

    # Whether a container of this image executes a +platform+ build: only
    # its own OS's — a Linux image cross-producing win64 runs no win64
    # binary. What `dev run` asks of an image placement; `dev build` asks
    # nothing of it, since what an image produces is the project's claim.
    #
    # @param platform [Lifecycle::Platform]
    # @return [Boolean]
    sig { params(platform: Lifecycle::Platform).returns(T::Boolean) }
    def executes?(platform)
      Lifecycle::Platform.for_host_os(T.must(@platform.split("/").first)) == platform
    end

    # @return [String] the floor pinned by digest — what the FROM line pulls
    sig { returns(String) }
    def floor_ref
      "#{@from}@sha256:#{@from_digest}"
    end

    # The Dockerfile dev builds. Root only for the apt layer and the marker;
    # the floor's final user is restored. The apt lists are removed so the
    # layer carries packages, not indexes.
    #
    # @return [String]
    sig { returns(String) }
    def dockerfile
      lines = [
        "FROM --platform=#{@platform} #{floor_ref}",
        "USER root",
        "ENV DEBIAN_FRONTEND=noninteractive",
      ]
      unless @apt.empty?
        lines << "RUN apt-get -y update \\"
        lines << "    && apt-get -y install --no-install-recommends #{@apt.join(" ")} \\"
        lines << "    && apt-get clean \\"
        lines << "    && rm -rf /var/lib/apt/lists/*"
      end
      lines << "ENV PATH=\"#{LINUXBREW_PREFIX}/bin:#{LINUXBREW_PREFIX}/sbin:$PATH\""
      lines << "ARG #{DIGEST_BUILD_ARG}"
      lines << "RUN install -d #{File.dirname(MARKER_PATH)} \\"
      lines << "    && printf 'name=%s\\ndigest=%s\\n' #{Shellwords.escape(@name)} \"$#{DIGEST_BUILD_ARG}\" > #{MARKER_PATH}"
      lines << "USER #{FLOOR_USER}"
      "#{lines.join("\n")}\n"
    end

    # @return [String] the image's identity: SHA-256 of the Dockerfile, 64 hex
    sig { returns(String) }
    def digest
      @digest ||= T.let(Digest::SHA256.hexdigest(dockerfile), T.nilable(String))
    end

    # @return [String] the first SHORT_DIGEST_LENGTH hex, for names and logs
    sig { returns(String) }
    def short_digest
      T.must(digest[0, SHORT_DIGEST_LENGTH])
    end

    # @return [String] the registry tag: the digest itself
    sig { returns(String) }
    def tag
      digest
    end

    # @return [String] the image's repository, `<registry>/<name>` — the
    #   project's own; every tag under it is one of this image's builds
    sig { returns(String) }
    def repository
      "#{@registry}/#{@name}"
    end

    # @return [String] the full image reference, `<repository>:<tag>`
    sig { returns(String) }
    def ref
      "#{repository}:#{tag}"
    end

    # @return [String] the registry's host — what `docker login` takes
    #   (`ghcr.io` of `ghcr.io/d3mlabs`)
    sig { returns(String) }
    def registry_host
      T.must(@registry.split("/").first)
    end

    # @return [Hash{String => String}] the build arg the marker reads
    sig { returns(T::Hash[String, String]) }
    def build_args
      { DIGEST_BUILD_ARG => digest }
    end

    # @return [String] what MARKER_PATH holds inside the image
    sig { returns(String) }
    def marker
      "name=#{@name}\n#{DIGEST_KEY}=#{digest}\n"
    end

    # @return [String] the platform as dev's key (`linux-x86_64`), variant dropped
    sig { returns(String) }
    def dev_platform
      self.class.dev_platform_of(@platform)
    end

    # The pin as the lock writes it: the platform this image resolved to
    # from the floor and the digest, stored beside the recipe — what
    # from_pin reads back and checks.
    #
    # @param pin [Dev::Deps::Dependency] the `:image` pin this was read from
    # @return [Dev::Deps::Dependency]
    sig { params(pin: Dev::Deps::Dependency).returns(Dev::Deps::Dependency) }
    def with_lock_facts(pin)
      pin.with(metadata: pin.metadata.merge(PLATFORM_KEY => @platform, DIGEST_KEY => digest))
    end
  end
end

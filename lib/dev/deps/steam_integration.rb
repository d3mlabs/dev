# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "dev/lifecycle/platform"
require_relative "dependency_target"
require_relative "integration"
require_relative "steam_cmd"

module Dev
  module Deps
    # Lifecycle handler for Steam application dependencies (steam integration).
    #
    # Provisions a Steam app (the Satisfactory Dedicated Server) into the store
    # on the host via SteamCMD, under ~/.dev/steam/<app id>/. Mirrors GhIntegration: a tree in the store, never a blob,
    # because the depot is large (~15 GB) — the published tree plus its marker
    # is the cache.
    #
    # The depot lands in <base>/<buildid>/install; consumers find the locked
    # buildid through `dev deps path steam <name>`. SteamCMD runs host-OS but forces the
    # depot platform (e.g. "linux") with +@sSteamCmdForcePlatformType, so a macOS
    # host can still provision the Linux server build. Which platform is
    # the pin's one target's (`SatisfactoryServer-linux64`, in dev's target
    # grammar); the spelling SteamCMD takes for it is this integration's
    # table ({PLATFORM_TYPES}) and leaves it nowhere.
    class SteamIntegration < Integration
      extend T::Sig

      class ProvisionError < StandardError; end
      class BuildMismatchError < StandardError; end

      # A steam pin is one depot in one tree; a `targets:` block naming
      # several describes nothing SteamCMD installs at once.
      class SeveralTargetsError < StandardError; end

      MARKER_FILE = ".dev-steam-build"
      SERVER_SUBDIR = "install"

      # SteamCMD's `@sSteamCmdForcePlatformType` value for each of dev's
      # platforms: the one place Steam's spelling of a platform lives.
      PLATFORM_TYPES = T.let(
        {
          Lifecycle::Platform::Linux64 => "linux",
          Lifecycle::Platform::Win64 => "windows",
          Lifecycle::Platform::Macos => "macos",
        }.freeze,
        T::Hash[Lifecycle::Platform, String],
      )

      # What a depot is provisioned for when its pin names no platform: the
      # dedicated server is Linux-only in our pipeline.
      DEFAULT_PLATFORM_TYPE = "linux"

      class << self
        extend T::Sig

        # A steam depot lives at `~/.dev/steam/<app>/<buildid>`: the app id
        # the lock records is the identity, the buildid the version.
        #
        # @param dep [Dependency] a locked steam dependency
        # @return [TreeKey]
        sig { override.params(dep: Dependency).returns(TreeKey) }
        def tree_key(dep)
          TreeKey.new(base: "#{Integration::TREES_ROOT}/steam/#{dep.metadata.fetch("app")}", version: dep.version, marker: MARKER_FILE)
        end
      end

      # Provision all steam dependencies.
      #
      # @param dependencies [Array<Dependency>] steam deps to install
      sig { params(dependencies: T::Array[Dependency]).void }
      def install_all(dependencies)
        dependencies.each { |dep| install(dep) }
      end

      private

      # An installed tree is a fact; a missing one is a step — SteamCMD's
      # bootstrap (SteamCmd.ensure!) runs with the terminal — and the fact
      # of where it landed.
      #
      # @param dep [Dependency]
      sig { params(dep: Dependency).void }
      def install(dep)
        key = tree_key(dep)
        if (installed = store!.tree(key))
          @ui.note("{{v}} #{dep.name}@#{dep.version} is installed at #{installed}")
          return
        end

        target_dir = store!.tree_path(key)
        published = @ui.step("Provisioning #{dep.name} (app #{dep.metadata["app"]}, build #{dep.version}) into #{target_dir}") do
          store!.publish_tree(key) do |staging|
            server_dir = staging / SERVER_SUBDIR
            FileUtils.mkdir_p(server_dir)
            provision(dep, server_dir)
            verify_build_id(dep, server_dir)
            staging
          end
        end
        @ui.note("{{v}} #{dep.name}@#{dep.version} installed at #{published / SERVER_SUBDIR}")
      end

      # SteamCMD boundary. Isolated so tests can stub it. +force_install_dir must
      # precede +login (it binds the install dir for the session that follows),
      # and `validate` makes the step self-healing after an interrupted download.
      #
      # @param dep [Dependency]
      # @param server_dir [Pathname] depot install dir
      # @raise [ProvisionError] if SteamCMD fails
      sig { params(dep: Dependency, server_dir: Pathname).void }
      def provision(dep, server_dir)
        _out, err, status = SteamCmd.run(
          "+@sSteamCmdForcePlatformType", platform_type(dep),
          "+force_install_dir", server_dir.to_s,
          "+login", "anonymous",
          "+app_update", dep.metadata["app"], "validate",
          "+quit",
        )
        return if status.success?

        raise ProvisionError, "steamcmd app_update #{dep.metadata["app"]} failed: #{err.strip}"
      end

      # The SteamCMD ForcePlatformType value the pin's depot is provisioned
      # for: the platform segment of its one target (`targets:` keyed by a
      # DependencyTarget, `SatisfactoryServer-linux64`), through
      # {PLATFORM_TYPES}. A pin written before dev#837 carries the group's
      # retired `platform:` under `platform` instead, in whatever spelling
      # the group wrote (ficsit's `LinuxServer`); it is read as before
      # ({#retired_platform_type}) until the relock the manifest's
      # deprecation note asks for writes the target. Neither means the
      # default.
      #
      # @param dep [Dependency] a locked steam depot
      # @return [String] steam platform type ("linux" / "windows" / "macos")
      # @raise [SeveralTargetsError] if the pin's `targets:` block names more than one
      sig { params(dep: Dependency).returns(String) }
      def platform_type(dep)
        targets = dep.metadata[Dependency::TARGETS]
        return retired_platform_type(dep.metadata["platform"]) if targets.nil?
        raise SeveralTargetsError, "#{dep.name}: a steam pin is one depot, and its lock names #{targets.keys.join(", ")}" unless targets.one?

        platform = DependencyTarget.parse(targets.keys.fetch(0), dependency: dep.name).platform
        platform ? PLATFORM_TYPES.fetch(platform) : DEFAULT_PLATFORM_TYPE
      end

      # The platform type for a pre-dev#837 pin's `platform`: the names
      # ficsit groups wrote (the only groups that named one), and any other
      # word as SteamCMD's own, lowercased.
      #
      # @param platform [String, nil] the group's platform as the pin carries it
      # @return [String] steam platform type
      sig { params(platform: T.nilable(String)).returns(String) }
      def retired_platform_type(platform)
        case platform
        when "LinuxServer" then "linux"
        when "WindowsServer", "Windows" then "windows"
        when nil then DEFAULT_PLATFORM_TYPE
        else platform.downcase
        end
      end

      # Confirm the installed depot matches the locked buildid. A mismatch means
      # the lock is stale (the public branch moved) — surface it so the user
      # re-runs dev deps update rather than silently testing a different build.
      #
      # @param dep [Dependency]
      # @param server_dir [Pathname]
      # @raise [ProvisionError] if the appmanifest is missing
      # @raise [BuildMismatchError] if the installed buildid differs from the lock
      sig { params(dep: Dependency, server_dir: Pathname).void }
      def verify_build_id(dep, server_dir)
        manifest = server_dir / "steamapps" / "appmanifest_#{dep.metadata["app"]}.acf"
        raise ProvisionError, "appmanifest not found at #{manifest}" unless manifest.file?

        installed_build = manifest.read[/"buildid"\s*"(\d+)"/, 1]
        return if installed_build == dep.version

        raise BuildMismatchError,
          "#{dep.name}: expected buildid #{dep.version}, installed #{installed_build.inspect} " \
          "— run dev deps update to re-pin"
      end
    end
  end
end

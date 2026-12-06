# typed: strict
# frozen_string_literal: true

require "stringio"
require_relative "dependency"
require_relative "dependency_target"
require_relative "lockfile"
require_relative "package_id"
require_relative "artifact_store"
require_relative "ficsit_integration"
require_relative "xcode_integration"
require_relative "gh_integration"
require_relative "wwise_integration"
require_relative "steam_integration"
require_relative "egs_integration"

module Dev
  module Deps
    # Read-only accessor over the lockfile + artifact store, surfaced as
    # `dev deps path`. It answers "where is a locked dep's artifact?"
    # — the cached zip for a ficsit mod target, the DEVELOPER_DIR for the
    # pinned Xcode, the published tree of a gh release or a wwise cache — so
    # consumers (deploy, build scripts, CI) resolve paths from the lockfile
    # instead of reconstructing the store's layout.
    class Accessor
      extend T::Sig

      # All five are the caller's problem, not dev's, so they descend from
      # the two roots Runner#exit_for prints as a clean `dev: …` line (exit
      # 1): a malformed invocation or an operand the lockfile does not know
      # is an ArgumentError; a locked dep whose artifact is not provisioned
      # yet ("run dev up") is a RuntimeError.
      class UsageError < RuntimeError; end
      class NotLockedError < ArgumentError; end
      class TargetNotLockedError < ArgumentError; end
      class NotCachedError < RuntimeError; end
      class NotInstalledError < RuntimeError; end

      USAGE = "usage: dev deps path ficsit <mod> <target> | dev deps path xcode | " \
        "dev deps path gh <name> | dev deps path steam <name> | dev deps path egs <name> | dev deps path wwise <name>"

      # @param lockfile [Lockfile] the project's lock
      # @param store [ArtifactStore] where published trees and cached blobs live
      # @param xcode_install_root [String] where Xcode bundles live (tests use a tmpdir)
      # @param host [String] this build host's OS ("darwin" / "linux"): a tree
      #   locked to another host is in that host's data root, never this one
      sig { params(lockfile: Lockfile, store: ArtifactStore, xcode_install_root: String, host: String).void }
      def initialize(lockfile:, store:, xcode_install_root: XcodeIntegration::INSTALL_ROOT, host: Deps.detect_host)
        @lockfile = lockfile
        @store = store
        @xcode_install_root = xcode_install_root
        @host = host
      end

      # Print the artifact path a `dev deps path …` invocation asks for.
      #
      # @param args [Array<String>] argv after `deps path`: the integration,
      #   then its name/target operands
      # @param out [IO, StringIO] output stream
      # @raise [UsageError] on an unrecognized invocation
      sig { params(args: T::Array[String], out: T.any(IO, StringIO)).void }
      def print_path(args, out: $stdout)
        raise UsageError, USAGE if args.size > 3

        integration, name, target = args
        out.puts(path(integration, name, target).to_s)
      end

      # Resolve the artifact path for a locked dependency.
      #
      # @param integration [String] integration name ("ficsit", "xcode", "gh", "steam", "egs" or "wwise")
      # @param name [String, nil] dependency name (e.g. "SML", "UnrealEngineMac", "Wwise"; unused for xcode)
      # @param target [String, nil] one of a ficsit mod's targets, in dev's
      #   grammar (e.g. "SML-server-linux64") — or in ficsit.app's spelling
      #   (e.g. "LinuxServer"), the operand before dev#837, still read
      # @return [Pathname] absolute path to the artifact
      # @raise [UsageError] for a missing/unsupported integration
      # @raise [NotLockedError] if the dep isn't in the lockfile
      # @raise [TargetNotLockedError] if the target isn't locked for the dep
      # @raise [NotCachedError] if the zip isn't in the cache (run dev up)
      # @raise [NotInstalledError] if the pinned Xcode, gh release or wwise cache isn't installed (run dev up)
      sig do
        params(
          integration: T.nilable(String),
          name: T.nilable(String),
          target: T.nilable(String),
        ).returns(Pathname)
      end
      def path(integration = nil, name = nil, target = nil)
        case integration
        when "ficsit" then ficsit_path(name, target)
        when "xcode" then xcode_developer_dir
        when "gh" then published_tree(:gh, name, placed_by: GhIntegration)
        when "steam" then published_tree(:steam, name, placed_by: SteamIntegration)
        when "egs" then published_tree(:egs, name, placed_by: EgsIntegration)
        when "wwise" then published_tree(:wwise, name, placed_by: WwiseIntegration)
        else raise UsageError, USAGE
        end
      end

      private

      # The published tree of a locked tree dep — the immutable directory its
      # integration publishes to the store at the place its identity names
      # (a gh release's tree, a steam depot, a wwise cache). Resolved from the
      # lock so a checkout always gets the version its lockfile names, not
      # whatever this machine installed last.
      #
      # @param integration [Symbol]
      # @param name [String, nil]
      # @param placed_by [Class<Integration>] the integration whose placement rule names the tree
      # @return [Pathname]
      sig { params(integration: Symbol, name: T.nilable(String), placed_by: T.class_of(Integration)).returns(Pathname) }
      def published_tree(integration, name, placed_by:)
        raise UsageError, USAGE unless name

        dep = find_dep(integration, name)
        key = placed_by.tree_key(dep)
        tree = @store.tree(key)
        return tree if tree

        # Each build host owns the data root for its platform: a
        # Mac never holds the linux engine, its container does, and no `dev
        # up` here would change that — the build scripts that need the path
        # ask from inside.
        locked_host = dep.metadata["host"]
        if locked_host && locked_host != @host
          raise NotInstalledError, "#{name}@#{dep.version} is locked to #{locked_host} hosts: it lives in the " \
            "#{locked_host} build host's data root (the build container, on a #{@host} machine), not this one — " \
            "ask for it from inside, in a container: command"
        end

        raise NotInstalledError, "#{name}@#{dep.version} is not installed at #{@store.tree_path(key)} — run dev up"
      end

      # @param name [String, nil]
      # @param operand [String, nil] the target as the caller spelled it
      # @return [Pathname]
      sig { params(name: T.nilable(String), operand: T.nilable(String)).returns(Pathname) }
      def ficsit_path(name, operand)
        raise UsageError, USAGE unless name && operand

        dep = find_dep(:ficsit, name)
        target, facts = locked_target(dep, operand)
        key = FicsitIntegration.cache_key(name: dep.name, version: dep.version, target:, hash: facts["hash"])
        @store.blob(key) || raise(NotCachedError, not_cached_message(dep, target.dependency_target(dep.name)))
      end

      # The install fetches a locked target where its platform executes or
      # where a dev.yml target builds for it (DependencyTargetSelection), so
      # a missing zip names the install that fetches it. Every SMR target
      # is built for a platform (FicsitTarget), so the target has one.
      #
      # @param dep [Dependency] the locked mod
      # @param target [DependencyTarget] the target asked for
      # @return [String]
      sig { params(dep: Dependency, target: DependencyTarget).returns(String) }
      def not_cached_message(dep, target)
        platform = T.must(target.platform)
        "#{dep.name} (#{target}) is not cached — dev up downloads it where #{platform} executes, " \
          "or for a target that builds for #{platform}: dev up --target <target>"
      end

      # The DEVELOPER_DIR of the locked Xcode pin — what build scripts export
      # so xcodebuild rides the pin (e.g. unreal-engine's Mac release job).
      #
      # @return [Pathname]
      sig { returns(Pathname) }
      def xcode_developer_dir
        dep = find_dep(:xcode, "xcode")
        developer_dir = Pathname(XcodeIntegration.developer_dir(dep.version, root: @xcode_install_root))
        unless developer_dir.directory?
          raise NotInstalledError,
            "xcode #{dep.version} is not installed at " \
            "#{XcodeIntegration.app_path(dep.version, root: @xcode_install_root)} — run dev up"
        end

        developer_dir
      end

      # @param integration [Symbol]
      # @param name [String]
      # @return [Dependency]
      sig { params(integration: Symbol, name: String).returns(Dependency) }
      def find_dep(integration, name)
        dep = @lockfile.pin(PackageId.new(integration:, name:))
        raise NotLockedError, "#{name} (#{integration}) is not in the lockfile — run dev deps update" unless dep

        dep
      end

      # The locked target an operand names, with its install facts. The
      # operand is the target in dev's grammar (`SML-server-linux64`) or,
      # for a script written before dev#837, in ficsit.app's (`LinuxServer`);
      # either way the lock is read through the integration, whichever
      # shape it was written in. The refusal names the targets as dev does.
      #
      # @param dep [Dependency] a locked ficsit mod
      # @param operand [String] the target as the caller spelled it
      # @return [Array(FicsitTarget, Hash)] the target and its locked { "hash", "link" }
      # @raise [TargetNotLockedError] if the operand names no locked target
      sig { params(dep: Dependency, operand: String).returns([FicsitTarget, T::Hash[String, T.untyped]]) }
      def locked_target(dep, operand)
        targets = FicsitIntegration.locked_targets(dep)
        target = targets.keys.find { |candidate| [candidate.dependency_target(dep.name).name, candidate.to_s].include?(operand) }
        unless target
          locked = targets.keys.map { |candidate| candidate.dependency_target(dep.name) }
          raise TargetNotLockedError, "#{dep.name} has no locked #{operand} target (locked: #{locked.join(", ")})"
        end

        [target, targets.fetch(target)]
      end
    end
  end
end

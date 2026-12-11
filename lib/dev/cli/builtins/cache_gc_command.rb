# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cache_ttl"
require "dev/cli/command"
require "dev/container_engine"
require "dev/deps/cache_gc"
require "dev/deps/default_branch_lock"
require "dev/deps/lockfile_store"
require "dev/lifecycle"

module Dev
  module Cli
    module Builtins
      # `dev cache gc [--ttl <span>] [--tool-caches]`: reclaim the trees in
      # the data root that no lock roots, no running job holds, and nothing
      # has used within the TTL — every base in the store, not just this
      # project's — the staging a dead publisher left, the engine's stale
      # Linuxbrew prefix volumes, the tags of the lock's images that the
      # lock no longer names, the project's artifact directories that are
      # no longer current and its release downloads past the TTL, and the
      # snapshot branches of dispatches to runners older than the retention
      # (the container mounts the checkout and mints none); with
      # `--tool-caches`, also drop the tools' download caches whole. A leaf
      # of the `cache` group.
      #
      # The roots are two locks: this checkout's, and the project's at the
      # default branch's tip on the remote — what the next job on this host
      # most likely needs. The second is read through gh at gc time and is
      # best-effort: with no gh, no auth or no network, gc says so and
      # roots this checkout's lock alone.
      class CacheGcCommand < BuiltinCommand
        extend T::Sig

        TTL_FLAG = "--ttl"
        TOOL_CACHES_FLAG = "--tool-caches"

        # Builds the GC over a project's locks (per-call project root),
        # speaking through the run's Ui.
        CacheGcFactory = T.type_alias do
          T.proc.params(lockfile: Dev::Deps::Lockfile, main_lockfile: T.nilable(Dev::Deps::Lockfile), ui: Dev::Ui).returns(Dev::Deps::CacheGc)
        end

        # Reads the lock at the remote's default branch for a checkout
        # (per-call project root).
        DefaultBranchLockFactory = T.type_alias do
          T.proc.params(root: Pathname).returns(Dev::Deps::DefaultBranchLock)
        end

        # Builds the store GC over the project's store, speaking through the
        # run's Ui.
        StoreGcFactory = T.type_alias do
          T.proc.params(store: Dev::Lifecycle::Store, ui: Dev::Ui).returns(Dev::Lifecycle::StoreGc)
        end

        # Builds the snapshot-branch namespace over a project's checkout
        # (per-call project root).
        SnapshotBranchesFactory = T.type_alias do
          T.proc.params(root: Pathname).returns(Dev::Lifecycle::SnapshotBranches)
        end

        # @param store [Dev::Lifecycle::Store, nil] the project's artifact
        #   store; nil for a project declaring no targets, which has none
        sig do
          params(
            store: T.nilable(Dev::Lifecycle::Store),
            cache_gc_factory: CacheGcFactory,
            default_branch_lock_factory: DefaultBranchLockFactory,
            store_gc_factory: StoreGcFactory,
            snapshot_branches_factory: SnapshotBranchesFactory,
          ).void
        end
        def initialize(
          store: nil,
          cache_gc_factory: ->(lockfile, main_lockfile, ui) {
            Dev::Deps::CacheGc.new(lockfile:, main_lockfile:, engine: Dev::ContainerEngine.resolve, ui:)
          },
          default_branch_lock_factory: ->(root) { Dev::Deps::DefaultBranchLock.new(root:) },
          store_gc_factory: ->(store, ui) { Dev::Lifecycle::StoreGc.new(store:, ui:) },
          snapshot_branches_factory: ->(root) {
            Dev::Lifecycle::SnapshotBranches.new(git: Dev::Lifecycle::Git.new(root:))
          }
        )
          super()
          @store = store
          @cache_gc_factory = cache_gc_factory
          @default_branch_lock_factory = default_branch_lock_factory
          @store_gc_factory = store_gc_factory
          @snapshot_branches_factory = snapshot_branches_factory
        end

        sig { override.returns(String) }
        def desc
          "Reclaim the trees, images, prefix volumes, artifacts, release downloads and runner snapshot branches nothing keeps"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(
              TTL_FLAG, takes_value: true,
              desc: "how long an unused tree or release download stays, as 7d, 12h, 30m; 0 keeps only what a lock roots " \
                    "or a running job holds (default: #{Dev::CacheTtl::DEFAULT})",
            ),
            Cli::Flag.new(TOOL_CACHES_FLAG, desc: "also drop the tools' download caches whole"),
          ]
        end

        # GC is maintenance over the cache, not a build: it reads the lockfile to
        # know what to keep and never needs the deps installed. It also runs as
        # cleanup after a failed `dev up` (CI's `if: always()` step), which is
        # exactly when the staleness guard would fire — and bury the real error
        # under "dependencies have never been installed".
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          project = context.project!
          ttl = parse_ttl(args)
          lockfile = Dev::Deps::LockfileStore.new(dir: project.root).read
          gc = @cache_gc_factory.call(lockfile, default_branch_lock(project.root, context.ui), context.ui)
          gc.gc(ttl:, images: project.project_images.pinned, tool_caches: args.flag?(TOOL_CACHES_FLAG))
          gc_store(ttl:, root: project.root, ui: context.ui)
          @snapshot_branches_factory.call(project.root).prune
        end

        private

        # The lock at the remote's default branch, or nil — said why —
        # when it cannot be read now.
        #
        # @param root [Pathname] the checkout
        # @param ui [Ui]
        # @return [Dev::Deps::Lockfile, nil]
        sig { params(root: Pathname, ui: Ui).returns(T.nilable(Dev::Deps::Lockfile)) }
        def default_branch_lock(root, ui)
          @default_branch_lock_factory.call(root).read
        rescue Dev::Deps::DefaultBranchLock::UnavailableError => e
          ui.note("{{x}} the default branch's lock is out of reach (#{e.message}) — rooting this checkout's lock alone")
          nil
        end

        # The lifecycle half, over the store the project has: what is
        # current is measured against the checkout as it is now.
        #
        # @param ttl [Dev::CacheTtl] how long a release download stays
        # @param root [Pathname] the project root, the checkout read
        # @param ui [Ui]
        # @return [void]
        sig { params(ttl: Dev::CacheTtl, root: Pathname, ui: Ui).void }
        def gc_store(ttl:, root:, ui:)
          store = @store
          return if store.nil?

          @store_gc_factory.call(store, ui).gc(state: Dev::Lifecycle::GitState.read(root), ttl:)
        end

        # Parse `--ttl <span>` / `--ttl=<span>`, defaulting to a week.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Dev::CacheTtl]
        # @raise [ArgumentError] when the span is not one
        sig { params(args: Cli::ParsedArgs).returns(Dev::CacheTtl) }
        def parse_ttl(args)
          raw = args.value(TTL_FLAG)
          return Dev::CacheTtl::DEFAULT if raw.nil?

          Dev::CacheTtl.parse(raw)
        rescue Dev::CacheTtl::InvalidError => e
          raise ArgumentError, "#{TTL_FLAG} #{e.message}"
        end
      end
    end
  end
end

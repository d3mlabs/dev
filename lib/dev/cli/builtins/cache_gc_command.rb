# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/container_engine"
require "dev/deps/cache_gc"
require "dev/deps/lockfile_service"
require "dev/lifecycle"

module Dev
  module Cli
    module Builtins
      # `dev cache gc [--keep N] [--tool-caches]`: reclaim stale tree
      # versions, the engine's stale Linuxbrew prefix volumes, the tags of
      # the lock's images that the lock no longer names, the project's
      # artifact directories that are no longer current and its oldest
      # release downloads, and the snapshot branches of dispatches to
      # runners older than the retention (the container mounts the
      # checkout and mints none); with `--tool-caches`, also drop the
      # tools' download caches whole. A leaf of the `cache` group.
      class CacheGcCommand < BuiltinCommand
        extend T::Sig

        KEEP_FLAG = "--keep"
        TOOL_CACHES_FLAG = "--tool-caches"

        # Builds the GC over a project's lockfile (per-call project root),
        # speaking through the run's Ui.
        CacheGcFactory = T.type_alias do
          T.proc.params(lockfile: Dev::Deps::Lockfile, ui: Dev::Ui).returns(Dev::Deps::CacheGc)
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
            store_gc_factory: StoreGcFactory,
            snapshot_branches_factory: SnapshotBranchesFactory,
          ).void
        end
        def initialize(
          store: nil,
          cache_gc_factory: ->(lockfile, ui) {
            Dev::Deps::CacheGc.new(lockfile:, engine: Dev::ContainerEngine.resolve, ui:)
          },
          store_gc_factory: ->(store, ui) { Dev::Lifecycle::StoreGc.new(store:, ui:) },
          snapshot_branches_factory: ->(root) {
            Dev::Lifecycle::SnapshotBranches.new(git: Dev::Lifecycle::Git.new(root:))
          }
        )
          super()
          @store = store
          @cache_gc_factory = cache_gc_factory
          @store_gc_factory = store_gc_factory
          @snapshot_branches_factory = snapshot_branches_factory
        end

        sig { override.returns(String) }
        def desc
          "Reclaim stale tree versions, build images, prefix volumes, stale artifacts, old release downloads and runner snapshot branches"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(
              KEEP_FLAG, takes_value: true,
              desc: "how many versions of each tree, and release downloads, to keep (default: #{Dev::Deps::CacheGc::DEFAULT_KEEP})",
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
          keep = parse_keep(args)
          gc = @cache_gc_factory.call(Dev::Deps::LockfileService.new(dir: project.root).read, context.ui)
          gc.gc(keep:, images: project.project_images.pinned, tool_caches: args.flag?(TOOL_CACHES_FLAG))
          gc_store(keep:, root: project.root, ui: context.ui)
          @snapshot_branches_factory.call(project.root).prune
        end

        private

        # The lifecycle half, over the store the project has: what is
        # current is measured against the checkout as it is now.
        #
        # @param keep [Integer] release downloads to retain
        # @param root [Pathname] the project root, the checkout read
        # @param ui [Ui]
        # @return [void]
        sig { params(keep: Integer, root: Pathname, ui: Ui).void }
        def gc_store(keep:, root:, ui:)
          store = @store
          return if store.nil?

          @store_gc_factory.call(store, ui).gc(state: Dev::Lifecycle::GitState.read(root), keep:)
        end

        # Parse `--keep N` / `--keep=N`, defaulting to the tight tree
        # retention.
        #
        # @param args [Array<String>]
        # @return [Integer]
        sig { params(args: Cli::ParsedArgs).returns(Integer) }
        def parse_keep(args)
          keep = args.value(KEEP_FLAG)
          keep ? Integer(keep) : Dev::Deps::CacheGc::DEFAULT_KEEP
        end
      end
    end
  end
end

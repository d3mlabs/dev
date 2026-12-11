# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/lifecycle/byte_size"
require "dev/cache_ttl"
require "dev/cli/command"
require "dev/container_engine"
require "dev/data_root"
require "dev/deps/cache_status"
require "dev/deps/default_branch_lock"
require "dev/deps/local_store"
require "dev/deps/lockfile_store"
require "dev/deps/running_mounts"
require "dev/deps/tree_retention"
require "dev/disk_usage"
require "dev/lifecycle"
require "dev/lifecycle/store_status"

module Dev
  module Cli
    module Builtins
      # `dev cache status [--ttl <span>] [--sizes]`: what the data root
      # holds and what `dev cache gc` would do with each entry — every
      # published tree with the reason it stays (a lock roots it, a
      # container mounts it, a job leases it, used within the TTL) or that
      # the next gc removes it; the project's artifacts and release
      # downloads by the same rules; the tool caches; the data root's
      # filesystem; and docker's totals, which are not dev's to reclaim. A
      # pure report: nothing is removed, nothing pulled. `--ttl` previews
      # another TTL's verdicts; `--sizes` adds a size column, the slow part
      # on a large store. A leaf of the `cache` group beside `gc`.
      #
      # The roots are read as gc reads them — this checkout's lock and the
      # default branch's through gh — so the verdicts are gc's; the
      # default branch's lock out of reach is said and the report goes on
      # with this checkout's alone.
      class CacheStatusCommand < BuiltinCommand
        extend T::Sig

        TTL_FLAG = "--ttl"
        SIZES_FLAG = "--sizes"

        # Reads the lock at the remote's default branch for a checkout.
        DefaultBranchLockFactory = T.type_alias do
          T.proc.params(root: Pathname).returns(Dev::Deps::DefaultBranchLock)
        end

        # Resolves the invoking user's engine, at the call rather than at
        # the command tree's construction.
        EngineFactory = T.type_alias { T.proc.returns(Dev::ContainerEngine) }

        # @param store [Dev::Lifecycle::Store, nil] the project's artifact
        #   store; nil for a project declaring no targets, which has none
        # @param out [IO, StringIO]
        # @param deps_store [Dev::Deps::ArtifactStore] the data root's trees
        # @param engine_factory [EngineFactory] whose running containers are asked
        # @param usage [Dev::DiskUsage] sizes and the filesystem
        # @param default_branch_lock_factory [DefaultBranchLockFactory]
        # @param data_root [String]
        sig do
          params(
            store: T.nilable(Dev::Lifecycle::Store),
            out: T.any(IO, StringIO),
            deps_store: Dev::Deps::ArtifactStore,
            engine_factory: EngineFactory,
            usage: Dev::DiskUsage,
            default_branch_lock_factory: DefaultBranchLockFactory,
            data_root: String,
          ).void
        end
        def initialize(
          store: nil,
          out: $stdout,
          deps_store: Dev::Deps::LocalStore.new,
          engine_factory: -> { Dev::ContainerEngine.resolve },
          usage: Dev::DiskUsage.new,
          default_branch_lock_factory: ->(root) { Dev::Deps::DefaultBranchLock.new(root:) },
          data_root: Dev::DataRoot.path
        )
          super()
          @store = store
          @out = out
          @deps_store = deps_store
          @engine_factory = engine_factory
          @usage = usage
          @default_branch_lock_factory = default_branch_lock_factory
          @data_root = data_root
        end

        sig { override.returns(String) }
        def desc
          "What the data root holds, and what dev cache gc would do with each entry"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(TTL_FLAG, takes_value: true, desc: "the TTL to judge by, as 7d, 12h, 30m or 0 (default: #{Dev::CacheTtl::DEFAULT})"),
            Cli::Flag.new(SIZES_FLAG, desc: "add each entry's size (du over the store; slow when it is large)"),
          ]
        end

        # A report over the cache reads the lockfile and never needs the
        # deps installed.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          project = context.project!
          ttl = parse_ttl(args)
          usage = args.flag?(SIZES_FLAG) ? @usage : nil
          now = Time.now
          engine = @engine_factory.call

          report_filesystem
          retention = Dev::Deps::TreeRetention.new(
            lockfile: Dev::Deps::LockfileStore.new(dir: project.root).read,
            main_lockfile: default_branch_lock(project.root),
            store: @deps_store, ttl:, mounts: Dev::Deps::RunningMounts.new(engine:).sources, now:,
          )
          Dev::Deps::CacheStatus.new(store: @deps_store, retention:, ttl:, out: @out, usage:).report
          report_store(project.root, ttl:, now:, usage:)
          report_docker(engine)
        end

        private

        # @return [void]
        sig { void }
        def report_filesystem
          filesystem = @usage.filesystem(Pathname(@data_root))
          return @out.puts "Data root #{@data_root}" unless filesystem

          used = Dev::Lifecycle::ByteSize.new(bytes: filesystem.used_bytes).approximate
          free = Dev::Lifecycle::ByteSize.new(bytes: filesystem.free_bytes).approximate
          @out.puts "Data root #{@data_root} on #{filesystem.device}: #{used} used, #{free} free"
        end

        # The lock at the remote's default branch, or nil — said why —
        # when it cannot be read now.
        #
        # @param root [Pathname]
        # @return [Dev::Deps::Lockfile, nil]
        sig { params(root: Pathname).returns(T.nilable(Dev::Deps::Lockfile)) }
        def default_branch_lock(root)
          @default_branch_lock_factory.call(root).read
        rescue Dev::Deps::DefaultBranchLock::UnavailableError => e
          @out.puts "The default branch's deps.lock is out of reach (#{e.message}); roots are this checkout's lock alone"
          nil
        end

        # @param root [Pathname]
        # @param ttl [Dev::CacheTtl]
        # @param now [Time]
        # @param usage [Dev::DiskUsage, nil]
        # @return [void]
        sig { params(root: Pathname, ttl: Dev::CacheTtl, now: Time, usage: T.nilable(Dev::DiskUsage)).void }
        def report_store(root, ttl:, now:, usage:)
          store = @store
          return if store.nil?

          Dev::Lifecycle::StoreStatus.new(store:, out: @out, usage:).report(state: Dev::Lifecycle::GitState.read(root), ttl:, now:)
        end

        # Docker's totals, from `docker system df`: not dev's to reclaim,
        # named with the commands that do.
        #
        # @param engine [Dev::ContainerEngine]
        # @return [void]
        sig { params(engine: Dev::ContainerEngine).void }
        def report_docker(engine)
          table = engine.capture(["system", "df", "--format", "{{.Type}}\t{{.Size}}\t{{.Reclaimable}}"])
          return @out.puts "Not dev's: docker not answering" if table.empty?

          totals = table.each_line.filter_map do |line|
            type, size, reclaimable = line.chomp.split("\t")
            next unless type && size

            "#{type.downcase} #{size}#{reclaimable ? " (#{reclaimable} reclaimable)" : ""}"
          end
          @out.puts "Not dev's: #{totals.join(", ")} — docker image prune -a, docker builder prune"
        end

        # @param args [Cli::ParsedArgs]
        # @return [Dev::CacheTtl]
        # @raise [ArgumentError]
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

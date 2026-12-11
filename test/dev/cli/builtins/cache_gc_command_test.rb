# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/builtins/cache_gc_command"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile_store"
require "dev/environment_image"
require "support/lifecycle_fixtures"
require "fileutils"
require "open3"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::CacheGcCommandTest < Minitest::Test
  include LifecycleFixtures
  include SorbetHelper

  test "cache gc is a maintenance verb: exempt from the staleness guard, never stamps" do
    Given "a cache command"
    command = build_command(typed_mock(Dev::Deps::CacheGc), typed_mock(Dev::Lifecycle::SnapshotBranches))

    Expect "the declarative traits"
    command.staleness_exempt? == true
    command.stamps? == false
    command.category == Dev::Cli::Command::Category::Workflow
    !command.hidden?
  end

  test "gc runs with the default TTL when --ttl is absent" do
    Given "a cache command over a GC and a quiet snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc"
    command.call(args: no_args, context: build_context)

    Then "the GC runs with the default TTL"
    1 * gc.gc(ttl: Dev::CacheTtl::DEFAULT, images: [], tool_caches: false)
    _ * branches.prune >> []
  end

  test "gc drops the tool caches only when --tool-caches is given" do
    Given "a cache command over a GC and a quiet snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc --tool-caches"
    command.call(args: parsed_args(command, ["--tool-caches"]), context: build_context)

    Then "the GC runs with the tool caches included"
    1 * gc.gc(ttl: Dev::CacheTtl::DEFAULT, images: [], tool_caches: true)
    _ * branches.prune >> []
  end

  test "gc honors --ttl, space-separated or inline, and 0: #{argv.inspect}" do
    Given "a cache command over a GC and a quiet snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc with the flag"
    command.call(args: parsed_args(command, argv), context: build_context)

    Then "the GC runs with the given TTL"
    1 * gc.gc(ttl: Dev::CacheTtl.parse(expected), images: [], tool_caches: false)
    _ * branches.prune >> []

    Where
    argv            | expected
    ["--ttl", "2d"] | "2d"
    ["--ttl=12h"]   | "12h"
    ["--ttl", "0"]  | "0"
  end

  test "a --ttl that is not a span is refused, naming the flag, before anything is collected" do
    Given "a cache command over a GC"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc --ttl 7"
    command.call(args: parsed_args(command, ["--ttl", "7"]), context: build_context)

    Then
    error = raises(ArgumentError)
    error.message.start_with?("--ttl \"7\" is not a TTL")
    0 * gc.gc
    0 * branches.prune
  end

  test "the default branch's lock is read in the checkout and handed to the GC beside this checkout's" do
    Given "a cache command whose default-branch lock reads a pin"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    main_lock = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "UnrealEngine", integration: :gh, group: :build, version: "5.6.1-css-87", hash: nil, metadata: {}),
    ])
    reader = typed_mock(Dev::Deps::DefaultBranchLock)
    roots = []
    command = build_command(gc, branches, default_branch_lock: ->(root) {
      roots << root
      reader
    })
    root = Pathname("/work/game")

    When "running cache gc"
    command.call(args: no_args, context: build_context(root:))

    Then "the reader was built over the checkout, and its lock reached the GC's factory"
    1 * reader.read >> main_lock
    1 * gc.gc(ttl: Dev::CacheTtl::DEFAULT, images: [], tool_caches: false)
    _ * branches.prune >> []
    roots == [root]
    @main_lockfiles == [main_lock]
  end

  test "a default branch lock out of reach is said, and gc goes on rooting this checkout's lock alone" do
    Given "a cache command whose default-branch lock cannot be read"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    reader = typed_mock(Dev::Deps::DefaultBranchLock)
    reader.stubs(:read).raises(Dev::Deps::DefaultBranchLock::UnavailableError, "error connecting to api.github.com")
    ui = RecordingUi.new
    command = build_command(gc, branches, default_branch_lock: ->(_root) { reader })

    When "running cache gc"
    command.call(args: no_args, context: build_context(ui:))

    Then "the reason is noted, the GC gets no main lock, and the rest runs"
    1 * gc.gc(ttl: Dev::CacheTtl::DEFAULT, images: [], tool_caches: false)
    1 * branches.prune >> []
    @main_lockfiles == [nil]
    ui.rows == [[:note, "{{x}} the default branch's lock is out of reach (error connecting to api.github.com) — rooting this checkout's lock alone", 0]]
  end

  test "gc is handed the lock's pinned images: what the docker half keeps" do
    Given "a checkout whose lock pins one image"
    root = Dir.mktmpdir("cache-gc-command-test")
    pin = Dev::Deps::Dependency.new(
      name: "snappy-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
        "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
      },
    )
    Dev::Deps::LockfileStore.new(dir: Pathname(root)).write(Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new([pin])))
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc in that checkout"
    command.call(args: no_args, context: build_context(root: Pathname(root)))

    Then "the GC is handed the one pinned image"
    1 * gc.gc(
      ttl: Dev::CacheTtl::DEFAULT,
      images: all_of(responds_with(:size, 1), includes(responds_with(:name, "snappy-linux"))),
      tool_caches: false,
    )
    _ * branches.prune >> []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "gc prunes the snapshot branches of the project's origin alongside the local tiers" do
    Given "a cache command over a GC and a snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc"
    command.call(args: no_args, context: build_context)

    Then "both tiers are collected"
    1 * gc.gc
    1 * branches.prune >> []
  end

  test "a project with targets has its artifact store collected too, at the checkout's commit and with the same TTL" do
    Given "a checkout at a commit, and a cache command over the project's store"
    root = checkout
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    store_gc = typed_mock(Dev::Lifecycle::StoreGc)
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root.to_s)
    command = build_command(gc, branches, store:, store_gc:)

    When "running cache gc --ttl 3d in that checkout"
    command.call(args: parsed_args(command, ["--ttl", "3d"]), context: build_context(root:))

    Then "the store gc runs over the tree as it is — clean, at HEAD — with the TTL"
    1 * gc.gc(ttl: Dev::CacheTtl.parse("3d"), images: [], tool_caches: false)
    1 * store_gc.gc(state: Dev::Lifecycle::GitState.new(sha: head(root), dirty: false), ttl: Dev::CacheTtl.parse("3d"))
    1 * branches.prune >> []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a project declaring no targets has no store, and nothing of the lifecycle half runs" do
    Given "a cache command without a store"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    store_gc = typed_mock(Dev::Lifecycle::StoreGc)
    command = build_command(gc, branches, store: nil, store_gc:)

    When "running cache gc"
    command.call(args: no_args, context: build_context)

    Then
    1 * gc.gc
    0 * store_gc.gc
    1 * branches.prune >> []
  end

  test "the default factories build the real GC over both locks, the default-branch reader over the checkout, the store gc over the store, and the snapshot namespace over its checkout" do
    Given "a command with its default collaborators"
    # The real CacheGc#gc shells out to docker, the real reader to gh and
    # the real prune to git, so the test intercepts the construction
    # boundaries and asserts the default factories' composition.
    root = Pathname.new("/tmp/cache-test")
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    store_gc = typed_mock(Dev::Lifecycle::StoreGc)
    reader = typed_mock(Dev::Deps::DefaultBranchLock)
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root.to_s)
    command = Dev::Cli::Builtins::CacheGcCommand.new(store:)

    When "running cache gc"
    command.call(args: no_args, context: build_context(root:))

    Then "the collaborators the factories built are the ones driven"
    1 * Dev::Deps::DefaultBranchLock.new(root:) >> reader
    1 * reader.read >> Dev::Deps::Lockfile::EMPTY
    1 * Dev::Deps::CacheGc.new(has_entries(lockfile: instance_of(Dev::Deps::Lockfile), main_lockfile: Dev::Deps::Lockfile::EMPTY)) >> gc
    1 * Dev::Lifecycle::StoreGc.new(store:, ui: anything) >> store_gc
    1 * Dev::Lifecycle::SnapshotBranches.new(has_entry(git: responds_with(:root, root))) >> branches
    1 * gc.gc(ttl: Dev::CacheTtl::DEFAULT, images: [], tool_caches: false)
    1 * store_gc.gc(state: instance_of(Dev::Lifecycle::GitState), ttl: Dev::CacheTtl::DEFAULT)
    1 * branches.prune >> []
  end

  private

  # The default-branch reader of a command built here reads nothing: the
  # lock the GC's factory is handed for main is recorded in @main_lockfiles.
  def build_command(gc, snapshot_branches, store: nil, store_gc: nil, default_branch_lock: ->(_root) { quiet_default_branch_lock })
    @main_lockfiles = []
    Dev::Cli::Builtins::CacheGcCommand.new(
      store:,
      cache_gc_factory: ->(_lockfile, main_lockfile, _ui) {
        @main_lockfiles << main_lockfile
        gc
      },
      default_branch_lock_factory: default_branch_lock,
      store_gc_factory: ->(_store, _ui) { store_gc },
      snapshot_branches_factory: ->(_root) { snapshot_branches },
    )
  end

  def quiet_default_branch_lock
    reader = typed_mock(Dev::Deps::DefaultBranchLock)
    reader.stubs(:read).returns(Dev::Deps::Lockfile::EMPTY)
    reader
  end

  def build_context(root: Pathname.new("/tmp/cache-test"), ui: typed_mock(Dev::Ui))
    Dev::Cli::ExecutionContext.new(
      ui:,
      project: Dev::Cli::ProjectContext.new(name: "TestProject", root: root),
    )
  end

  # A git checkout with one commit, clean.
  def checkout
    root = Pathname(Dir.mktmpdir("cache-gc-checkout-"))
    git(root, "init", "-q")
    (root / "README").write("")
    git(root, "add", ".")
    git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one")
    root
  end

  def head(root)
    git(root, "rev-parse", "--short=#{Dev::Lifecycle::GitState::SHORT_SHA_LENGTH}", "HEAD").strip
  end

  def git(root, *args)
    out, status = Open3.capture2e("git", "-C", root.to_s, *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end
end

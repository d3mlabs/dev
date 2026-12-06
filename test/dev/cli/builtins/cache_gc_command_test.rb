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

  test "gc runs with the default retention when --keep is absent" do
    Given "a cache command over a GC and a quiet snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc"
    command.call(args: no_args, context: build_context)

    Then "the GC runs with the default retention"
    1 * gc.gc(keep: Dev::Deps::CacheGc::DEFAULT_KEEP, images: [], tool_caches: false)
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
    1 * gc.gc(keep: Dev::Deps::CacheGc::DEFAULT_KEEP, images: [], tool_caches: true)
    _ * branches.prune >> []
  end

  test "gc honors the space-separated --keep flag" do
    Given "a cache command over a GC and a quiet snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc --keep 5"
    command.call(args: parsed_args(command, ["--keep", "5"]), context: build_context)

    Then "the GC runs with the given retention"
    1 * gc.gc(keep: 5, images: [], tool_caches: false)
    _ * branches.prune >> []
  end

  test "gc honors the inline --keep=N flag" do
    Given "a cache command over a GC and a quiet snapshot namespace"
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    command = build_command(gc, branches)

    When "running cache gc --keep=3"
    command.call(args: parsed_args(command, ["--keep=3"]), context: build_context)

    Then "the GC runs with the given retention"
    1 * gc.gc(keep: 3, images: [], tool_caches: false)
    _ * branches.prune >> []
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
      keep: Dev::Deps::CacheGc::DEFAULT_KEEP,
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

  test "a project with targets has its artifact store collected too, at the checkout's commit and with the same retention" do
    Given "a checkout at a commit, and a cache command over the project's store"
    root = checkout
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    store_gc = typed_mock(Dev::Lifecycle::StoreGc)
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root.to_s)
    command = build_command(gc, branches, store:, store_gc:)

    When "running cache gc --keep 3 in that checkout"
    command.call(args: parsed_args(command, ["--keep", "3"]), context: build_context(root:))

    Then "the store gc runs over the tree as it is — clean, at HEAD — with the retention"
    1 * gc.gc(keep: 3, images: [], tool_caches: false)
    1 * store_gc.gc(state: Dev::Lifecycle::GitState.new(sha: head(root), dirty: false), keep: 3)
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

  test "the default factories build the real GC over the project lockfile, the store gc over the store, and the snapshot namespace over its checkout" do
    Given "a command with its default collaborators"
    # The real CacheGc#gc shells out to docker and the real prune to git, so
    # the test intercepts both construction boundaries and asserts the
    # default factories' composition.
    root = Pathname.new("/tmp/cache-test")
    gc = typed_mock(Dev::Deps::CacheGc)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    store_gc = typed_mock(Dev::Lifecycle::StoreGc)
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: root.to_s)
    command = Dev::Cli::Builtins::CacheGcCommand.new(store:)

    When "running cache gc"
    command.call(args: no_args, context: build_context(root:))

    Then "the collaborators the factories built are the ones driven"
    1 * Dev::Deps::CacheGc.new(has_entry(lockfile: instance_of(Dev::Deps::Lockfile))) >> gc
    1 * Dev::Lifecycle::StoreGc.new(store:, ui: anything) >> store_gc
    1 * Dev::Lifecycle::SnapshotBranches.new(has_entry(git: responds_with(:root, root))) >> branches
    1 * gc.gc(keep: Dev::Deps::CacheGc::DEFAULT_KEEP, images: [], tool_caches: false)
    1 * store_gc.gc(state: instance_of(Dev::Lifecycle::GitState), keep: Dev::Deps::CacheGc::DEFAULT_KEEP)
    1 * branches.prune >> []
  end

  private

  def build_command(gc, snapshot_branches, store: nil, store_gc: nil)
    Dev::Cli::Builtins::CacheGcCommand.new(
      store:,
      cache_gc_factory: ->(_lockfile, _ui) { gc },
      store_gc_factory: ->(_store, _ui) { store_gc },
      snapshot_branches_factory: ->(_root) { snapshot_branches },
    )
  end

  def build_context(root: Pathname.new("/tmp/cache-test"))
    Dev::Cli::ExecutionContext.new(
      ui: typed_mock(Dev::Ui),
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

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/cache_status_command"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "support/fake_container_engine"
require "support/lifecycle_fixtures"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# df and du without the tools: one filesystem, fixed sizes.
class ScriptedDiskUsage < Dev::DiskUsage
  attr_reader :asked

  def initialize(filesystem:, sizes: {})
    @filesystem = filesystem
    @sizes = sizes
    @asked = []
  end

  def filesystem(_path)
    @filesystem
  end

  def size(path)
    @asked << path.to_s
    @sizes[path.to_s]
  end
end unless defined?(ScriptedDiskUsage)

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::CacheStatusCommandTest < Minitest::Test
  include LifecycleFixtures
  include SorbetHelper

  DAY = 24 * 60 * 60
  ENGINE_REPO = "d3mlabs/unreal-engine"
  FILESYSTEM = Dev::DiskUsage::Filesystem.new(device: "/dev/sdd", used_bytes: 357 * (1024**3), free_bytes: 600 * (1024**3))

  def setup
    @data_root = Dir.mktmpdir("cache-status-data-root-")
    @project_root = Pathname(Dir.mktmpdir("cache-status-project-"))
    @out = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@data_root)
    FileUtils.rm_rf(@project_root)
    super
  end

  def publish(base, version, used_days_ago:)
    dir = File.join(@data_root, base, version)
    FileUtils.mkdir_p(dir)
    path = File.join(dir, ".dev-gh-release")
    File.write(path, version)
    stamp = Time.now - (used_days_ago * DAY)
    File.utime(stamp, stamp, path)
    dir
  end

  def lock_engine(version)
    Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "UnrealEngine", integration: :gh, group: :build, version:, hash: nil, metadata: { "repo" => ENGINE_REPO }),
    ])
  end

  def reader_of(lockfile)
    reader = typed_mock(Dev::Deps::DefaultBranchLock)
    reader.stubs(:read).returns(lockfile)
    reader
  end

  def build_command(engine: FakeContainerEngine.new, usage: ScriptedDiskUsage.new(filesystem: FILESYSTEM), store: nil,
    default_branch_lock: ->(_root) { reader_of(Dev::Deps::Lockfile::EMPTY) })
    Dev::Cli::Builtins::CacheStatusCommand.new(
      store:, out: @out, deps_store: Dev::Deps::LocalStore.new(data_root: @data_root, job: nil),
      engine_factory: -> { engine }, usage:, default_branch_lock_factory: default_branch_lock, data_root: @data_root,
    )
  end

  def build_context
    Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui), project: Dev::Cli::ProjectContext.new(name: "TestProject", root: @project_root))
  end

  test "cache status is a report: exempt from the staleness guard, never stamps, two flags" do
    Given
    command = build_command

    Expect
    command.staleness_exempt? == true
    command.stamps? == false
    command.category == Dev::Cli::Command::Category::Workflow
    command.flags.map(&:name) == ["--ttl", "--sizes"]
  end

  test "status reports the filesystem, every tree with gc's verdict by both locks and the running containers, the tool caches, and docker's totals" do
    Given "this checkout pinning wine-8, main pinning wine-9, a container mounting css-87, an old orphan, and docker's df"
    Dev::Deps::LockfileStore.new(dir: @project_root).write(lock_engine("5.8.0-wine-8"))
    publish("gh/#{ENGINE_REPO}", "5.8.0-wine-8", used_days_ago: 30)
    publish("gh/#{ENGINE_REPO}", "5.8.0-wine-9", used_days_ago: 30)
    mounted = publish("gh/satisfactorymodding/UnrealEngine", "5.6.1-css-87", used_days_ago: 30)
    publish("gh/d3mlabs/snappy-starter-project", "starter-1", used_days_ago: 63)
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      case args
      when ["ps", "-q"] then "abc\n"
      when ["inspect", "--format", Dev::Deps::RunningMounts::INSPECT_FORMAT, "abc"] then "/dev-snappy\t#{mounted}\n"
      when ["system", "df", "--format", "{{.Type}}\t{{.Size}}\t{{.Reclaimable}}"]
        "Images\t75.2GB\t60.1GB (80%)\nBuild Cache\t0B\t0B\n"
      else ""
      end
    })
    command = build_command(engine:, default_branch_lock: ->(_root) { reader_of(lock_engine("5.8.0-wine-9")) })

    When
    command.call(args: no_args, context: build_context)

    Then
    @out.string == <<~REPORT
      Data root #{@data_root} on /dev/sdd: 357 GiB used, 600 GiB free
      Trees (ttl 7d)
        gh/d3mlabs/snappy-starter-project/starter-1       used 63d ago — next gc removes it
        gh/d3mlabs/unreal-engine/5.8.0-wine-8             root: this checkout's deps.lock
        gh/d3mlabs/unreal-engine/5.8.0-wine-9             root: the default branch's deps.lock
        gh/satisfactorymodding/UnrealEngine/5.6.1-css-87  mounted: dev-snappy
      Tool caches: none
      Not dev's: images 75.2GB (60.1GB (80%) reclaimable), build cache 0B (0B reclaimable) — docker image prune -a, docker builder prune
    REPORT
  end

  test "--ttl previews another TTL's verdicts, --sizes asks du for each tree, and a default-branch lock out of reach is said" do
    Given "a tree used two days ago, a reader that cannot reach main, and du answering"
    tree = publish("gh/#{ENGINE_REPO}", "5.8.0-wine-8", used_days_ago: 2)
    usage = ScriptedDiskUsage.new(filesystem: FILESYSTEM, sizes: { tree => 67 * (1024**3) })
    reader = typed_mock(Dev::Deps::DefaultBranchLock)
    reader.stubs(:read).raises(Dev::Deps::DefaultBranchLock::UnavailableError, "gh is not authenticated (gh auth login)")
    command = build_command(usage:, default_branch_lock: ->(_root) { reader })

    When "running cache status --ttl 1d --sizes"
    command.call(args: parsed_args(command, ["--ttl", "1d", "--sizes"]), context: build_context)

    Then
    usage.asked == [tree]
    @out.string == <<~REPORT
      Data root #{@data_root} on /dev/sdd: 357 GiB used, 600 GiB free
      The default branch's deps.lock is out of reach (gh is not authenticated (gh auth login)); roots are this checkout's lock alone
      Trees (ttl 1d)
        gh/d3mlabs/unreal-engine/5.8.0-wine-8  67 GiB  used 2d ago — next gc removes it
      Tool caches: none
      Not dev's: docker not answering
    REPORT
  end

  test "without --sizes du is never run, and a filesystem df cannot read is the bare root" do
    Given
    publish("gh/#{ENGINE_REPO}", "5.8.0-wine-8", used_days_ago: 2)
    usage = ScriptedDiskUsage.new(filesystem: nil)
    command = build_command(usage:)

    When
    command.call(args: no_args, context: build_context)

    Then
    usage.asked == []
    @out.string.lines.first == "Data root #{@data_root}\n"
  end

  test "a project with targets has its store reported too, at the checkout's state" do
    Given "a checkout at a commit and a store holding one release download"
    git(@project_root, "init", "-q")
    (@project_root / "README").write("")
    git(@project_root, "add", ".")
    git(@project_root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one")
    store = Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: all_declarations, data_root: @data_root)
    release = store.release_dir(Dev::Lifecycle::ReleaseTag.new("1.2.0"))
    release.mkpath
    command = build_command(store:)

    When
    command.call(args: no_args, context: build_context)

    Then
    @out.string.include?("Artifacts under #{store.root}\n  none\nReleases under #{store.releases_dir}\n  v1.2.0  written 0m ago\n")
  end

  test "built with no factories, the command resolves the container engine and reads the default branch's lock through gh" do
    Given "a command with the real factories; the engine and gh are intercepted at their construction seams"
    publish("gh/#{ENGINE_REPO}", "5.8.0-wine-9", used_days_ago: 30)
    command = Dev::Cli::Builtins::CacheStatusCommand.new(
      out: @out, deps_store: Dev::Deps::LocalStore.new(data_root: @data_root, job: nil),
      usage: ScriptedDiskUsage.new(filesystem: FILESYSTEM), data_root: @data_root,
    )

    When
    command.call(args: no_args, context: build_context)

    Then "the resolved engine answers the mounts and df; the reader built on the project root supplies main's roots"
    1 * Dev::ContainerEngine.resolve >> FakeContainerEngine.new
    1 * Dev::Deps::DefaultBranchLock.new(root: @project_root) >> reader_of(lock_engine("5.8.0-wine-9"))
    @out.string.include?("  gh/d3mlabs/unreal-engine/5.8.0-wine-9  root: the default branch's deps.lock\n")
  end

  test "a --ttl that is not a span is refused naming the flag, before anything is reported" do
    Given
    command = build_command

    When
    command.call(args: parsed_args(command, ["--ttl", "7"]), context: build_context)

    Then
    error = raises(ArgumentError)
    error.message.start_with?("--ttl \"7\" is not a TTL")
    @out.string.empty?
  end

  private

  def git(root, *args)
    out, status = Open3.capture2e("git", "-C", root.to_s, *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end
end

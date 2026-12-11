# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/cache_gc"
require "dev/prefix_volumes"
require "dev/deps/lockfile"
require "dev/deps/dependency"
require "dev/deps/local_store"
require "dev/environment_image"
require "support/fake_container_engine"
require "set"
require "tmpdir"

# CacheGc with the docker boundary replaced by a fixed mounted set, so the
# tree retention logic runs for real against the filesystem with no docker
# dependency.
class FixtureCacheGc < Dev::Deps::CacheGc
  def initialize(mounted: [], job: nil, **kwargs)
    super(engine: FakeContainerEngine.new, job: job, **kwargs)
    @mounted_fixture = Set.new(mounted)
  end

  private

  def running_mount_sources
    @mounted_fixture
  end
end unless defined?(FixtureCacheGc)

transform!(RSpock::AST::Transformation)
class Dev::Deps::CacheGcTest < Minitest::Test
  DAY = 24 * 60 * 60
  ENGINE_REPO = "d3mlabs/unreal-engine"

  # Publish version dirs under base, each last used the given number of
  # days ago: `seed_versions(base, { "a" => 10, "b" => 0 })`.
  def seed_versions(base, used_days_ago, marker: ".dev-gh-release")
    used_days_ago.each do |version, days|
      dir = File.join(base, version)
      FileUtils.mkdir_p(dir)
      marker_path = File.join(dir, marker)
      File.write(marker_path, version)
      stamp = Time.now - (days * DAY)
      File.utime(stamp, stamp, marker_path)
    end
  end

  # A job's lease on a version, held the given seconds ago.
  def lease(base, version, holder:, held_seconds_ago: 0)
    path = File.join(base, version, ".dev-lease-#{holder}")
    File.write(path, holder)
    stamp = Time.now - held_seconds_ago
    File.utime(stamp, stamp, path)
  end

  # A lock pinning a gh engine; the store places it at <data root>/gh/<repo>/<version>.
  def lock_engine(version:, name: "UnrealEngine")
    Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: name, integration: :gh, group: :build,
        version: version, hash: nil, metadata: { "repo" => ENGINE_REPO },
      ),
    ])
  end

  # The base the store derives for ENGINE_REPO under data root dir.
  def engine_base(dir)
    File.join(dir, "gh", "d3mlabs", "unreal-engine")
  end

  def build_gc(dir, lockfile, **opts)
    FixtureCacheGc.new(ui: RecordingUi.new, lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir, job: nil), **opts)
  end

  test "gc keeps the locked version, what was used within the TTL, and what is mounted or leased; the rest goes, oldest first" do
    Given "seven versions: locked but unused for a month, used today, used 6 days ago, two unused for 8 and 30 days, " \
          "one mounted, one leased by a running job — all but the first three past the TTL"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = engine_base(dir)
    seed_versions(base, { "locked" => 30, "today" => 0, "recent" => 6, "stale" => 8, "ancient" => 30, "mounted" => 20, "leased" => 20 })
    lease(base, "leased", holder: "acme-widget-2-1-build")
    ui = RecordingUi.new
    gc = build_gc(dir, lock_engine(version: "locked"), ui: ui, mounted: [File.join(base, "mounted")])

    When "collecting at the default TTL, twice"
    gc.gc
    rows_after_first = ui.rows.dup
    gc.gc

    Then "the two unused past the TTL are reclaimed, oldest first, a spin each in the base's frame; everything else stands"
    Dir.children(base).sort == %w[leased locked mounted recent today]
    rows_after_first == [
      [:frame, "Trees under ~/.dev/gh/d3mlabs/unreal-engine: 2 stale", 0],
      [:spin, "Removing #{base}/ancient (last used 30d ago)", 1],
      [:spin, "Removing #{base}/stale (last used 8d ago)", 1],
    ]
    ui.rows == rows_after_first # the warm second pass, with nothing stale, says nothing

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "ttl 0 keeps roots and in-use trees only" do
    Given "a locked version, one used minutes ago, one five hours ago, one mounted, one leased"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = engine_base(dir)
    seed_versions(base, { "locked" => 30, "today" => 0, "earlier" => 5.0 / 24, "mounted" => 0, "leased" => 0 })
    lease(base, "leased", holder: "acme-widget-2-1-build")
    ui = RecordingUi.new
    gc = build_gc(dir, lock_engine(version: "locked"), ui: ui, mounted: [File.join(base, "mounted")])

    When "collecting with ttl: 0"
    gc.gc(ttl: Dev::CacheTtl::ZERO)

    Then "the two merely used, being neither roots nor in use, are reclaimed, their ages in minutes and hours"
    Dir.children(base).sort == %w[leased locked mounted]
    ui.rows == [
      [:frame, "Trees under ~/.dev/gh/d3mlabs/unreal-engine: 2 stale", 0],
      [:spin, "Removing #{base}/earlier (last used 5h ago)", 1],
      [:spin, "Removing #{base}/today (last used 0m ago)", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the default branch's lock roots trees this checkout's lock does not name" do
    Given "this checkout on a branch pinning v6; main pins v5; both unused past the TTL beside an old v4"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = engine_base(dir)
    seed_versions(base, { "v4" => 20, "v5" => 20, "v6" => 20 })
    gc = build_gc(dir, lock_engine(version: "v6"), main_lockfile: lock_engine(version: "v5"))

    When "collecting"
    gc.gc

    Then "both locks' versions stand; v4 goes"
    Dir.children(base).sort == %w[v5 v6]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a lease past its age holds nothing, and the gc's own job releases its leases before judging" do
    Given "one version held by a job that died a day and a half ago, one held by this gc's own job; both unused past the TTL"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = engine_base(dir)
    seed_versions(base, { "locked" => 0, "dead-job" => 20, "own-job" => 20 })
    own = Dev::ActionsJob.new(run_id: "7", attempt: "1", name: "build", repository: "acme/widget")
    lease(base, "dead-job", holder: "acme-widget-1-1-build", held_seconds_ago: 36 * 60 * 60)
    lease(base, "own-job", holder: own.lease_holder)
    gc = build_gc(dir, lock_engine(version: "locked"), job: own)

    When "collecting"
    gc.gc

    Then "neither lease kept its tree"
    Dir.children(base).sort == %w[locked]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc visits every base in the store: a tree no lock names anymore goes once past the TTL, and stays while recent" do
    Given "the locked engine, and two bases no lock names — one unused for a month, one used yesterday"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    seed_versions(engine_base(dir), { "c" => 0 })
    orphan_old = File.join(dir, "gh", "satisfactorymodding", "UnrealEngine")
    orphan_recent = File.join(dir, "steam", "1690800")
    seed_versions(orphan_old, { "5.6.1-css-87" => 30 })
    seed_versions(orphan_recent, { "v1.4.0" => 1 }, marker: ".dev-steam-build")
    ui = RecordingUi.new
    gc = build_gc(dir, lock_engine(version: "c"), ui: ui)

    When "collecting"
    gc.gc

    Then "the month-old orphan is reclaimed under its own base's frame; the recent one and the engine stand"
    !File.exist?(File.join(orphan_old, "5.6.1-css-87"))
    File.exist?(File.join(orphan_recent, "v1.4.0"))
    Dir.children(engine_base(dir)) == ["c"]
    ui.rows == [
      [:frame, "Trees under ~/.dev/gh/satisfactorymodding/UnrealEngine: 1 stale", 0],
      [:spin, "Removing #{orphan_old}/5.6.1-css-87 (last used 30d ago)", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a platform-keyed tree is rooted under this host's platform; another platform's trees of the same base are trees of their own" do
    Given "a per-platform tool locked at 3.4.0; under this platform 3.4.0 and an old 3.3.0; under another platform an old 3.4.0 and a recent 3.2.0"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = File.join(dir, "gh", "SteamRE", "DepotDownloader")
    mine = Dev::Platform.current
    other = mine == "linux-x86_64" ? "darwin-arm64" : "linux-x86_64"
    seed_versions(File.join(base, mine), { "DepotDownloader_3.3.0" => 20, "DepotDownloader_3.4.0" => 20 })
    seed_versions(File.join(base, other), { "DepotDownloader_3.4.0" => 20, "DepotDownloader_3.2.0" => 1 })
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "DepotDownloader", integration: :gh, group: :app,
        version: "DepotDownloader_3.4.0", hash: nil,
        metadata: { "repo" => "SteamRE/DepotDownloader", "asset_pattern" => "DepotDownloader-{os}-{arch}.zip",
                    "asset_os" => { "darwin" => "macos" }, "asset_arch" => { "x86_64" => "x64" } }),
    ])
    ui = RecordingUi.new
    gc = build_gc(dir, lockfile, ui: ui)

    When "collecting"
    gc.gc

    Then "this platform keeps the locked version alone; the other platform keeps its recent one, its old 3.4.0 being no root here"
    Dir.children(File.join(base, mine)) == ["DepotDownloader_3.4.0"]
    Dir.children(File.join(base, other)) == ["DepotDownloader_3.2.0"]
    ui.rows.map { |row| row.first(2) }.sort == [
      [:frame, "Trees under ~/.dev/gh/SteamRE/DepotDownloader/#{mine}: 1 stale"],
      [:frame, "Trees under ~/.dev/gh/SteamRE/DepotDownloader/#{other}: 1 stale"],
      [:spin, "Removing #{base}/#{mine}/DepotDownloader_3.3.0 (last used 20d ago)"],
      [:spin, "Removing #{base}/#{other}/DepotDownloader_3.4.0 (last used 20d ago)"],
    ].sort

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc roots a cmake source by the version its tree is keyed on, not the pin's label" do
    Given "a url source published under its digest beside two old digests, locked under a display label"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = File.join(dir, "cmake", "example.com", "boost-1.90.0.tar.gz")
    seed_versions(base, { "SHA256=aaaa" => 20, "SHA256=bbbb" => 20, "SHA256=cccc" => 20 }, marker: ".dev-cmake-source")
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "boost", integration: :url, group: :app,
        version: "1.90.0", hash: "SHA256=aaaa", metadata: { "url" => "https://example.com/boost-1.90.0.tar.gz" }),
    ])
    gc = build_gc(dir, lockfile)

    When "collecting"
    gc.gc

    Then "the locked digest survives alone; the label never names a tree"
    Dir.children(base) == ["SHA256=aaaa"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc leaves tool caches alone by default and drops them whole when asked" do
    Given "a store with two tool caches the tools have filled, and a locked engine"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir, job: nil)
    (store.tool_cache("bundler") / "gems").mkpath
    (store.tool_cache("brew") / "bottle.tar.gz").write("bottle")
    seed_versions(engine_base(dir), { "c" => 0 })
    ui = RecordingUi.new
    gc = FixtureCacheGc.new(lockfile: lock_engine(version: "c"), store: store, ui: ui)

    When "collecting without, then with, tool caches"
    gc.gc
    untouched = store.tool_caches
    gc.gc(tool_caches: true)

    Then "the default pass never reaches into a tool's cache; the explicit pass removes each as a unit, a spin each in the tier's frame"
    untouched == %w[brew bundler]
    store.tool_caches == []
    ui.rows == [
      [:frame, "Tool caches: 2", 0],
      [:spin, "Removing tool cache #{dir}/tool-caches/brew", 1],
      [:spin, "Removing tool cache #{dir}/tool-caches/bundler", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc removes the staging a dead publisher left and leaves an extract in progress alone" do
    Given "a published version, a staging dir two hours old, and one written just now"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    base = engine_base(dir)
    seed_versions(base, { "c" => 0 })
    dead = File.join(base, ".staging-999-deadbeef")
    FileUtils.mkdir_p(dead)
    File.utime(Time.now - 7200, Time.now - 7200, dead)
    FileUtils.mkdir_p(File.join(base, ".staging-1000-cafe"))
    ui = RecordingUi.new
    gc = build_gc(dir, lock_engine(version: "c"), ui: ui)

    When "collecting"
    gc.gc

    Then "the dead staging is gone with a note in its frame; the live one and the version remain"
    Dir.children(base).sort == [".staging-1000-cafe", "c"]
    ui.rows == [
      [:frame, "Staging: 1 stale", 0],
      [:note, "{{v}} removed stale staging #{dead}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "running_mount_sources collects every running container's mount sources" do
    Given "an engine whose docker reports two containers with mounts"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      case args
      when ["ps", "-q"] then "abc\ndef\n"
      when ["inspect", "--format", "{{range .Mounts}}{{.Source}}\n{{end}}", "abc", "def"]
        "/mnt/engine\n\n/mnt/cache\n"
      else ""
      end
    })
    gc = Dev::Deps::CacheGc.new(ui: RecordingUi.new, lockfile: Dev::Deps::Lockfile::EMPTY, engine: engine, job: nil)

    When "collecting mount sources"
    sources = gc.send(:running_mount_sources)

    Then "both sources are present, blank lines dropped"
    sources == Set.new(["/mnt/engine", "/mnt/cache"])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A prefix volume whose name carries no host user (a renamed user's;
  # Linux's bare dev-linuxbrew from before the per-user split, #343) holds a
  # bootstrapped brew and every keg it poured, and nothing will mount it
  # again — unless a container from before still does, and that container
  # is its checkout's to recreate first.
  test "gc removes the stale prefix volumes no container mounts, keeps a mounted one and says why, and leaves live ones alone" do
    Given "an engine with both users' volumes, the legacy one still mounted by an old container, and a gone user's"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      case args
      in ["volume", "ls", *] then "dev-linuxbrew\ndev-linuxbrew-runner\ndev-linuxbrew-olduser\ndev-linuxbrew-jp\n"
      in ["ps", "-a", "--filter", "volume=dev-linuxbrew", *] then "dev-snappy-linux-abc\n"
      else ""
      end
    })
    volumes = Dev::PrefixVolumes.new(engine: engine, host_os: "linux", user_exists: ->(name) { %w[jp runner].include?(name) })
    ui = RecordingUi.new
    gc = Dev::Deps::CacheGc.new(lockfile: Dev::Deps::Lockfile::EMPTY, engine: engine, ui: ui, prefix_volumes: volumes, job: nil)

    When
    gc.gc

    Then "the removal is a spin, the kept volume a fact with its reason, and the live ones unmentioned"
    engine.runs.include?(["volume", "rm", "dev-linuxbrew-olduser"])
    engine.runs.select { |*run| run.flatten.first(2) == %w[volume rm] } == [["volume", "rm", "dev-linuxbrew-olduser"]]
    ui.rows == [
      [:frame, "Prefix volumes: 2 stale", 0],
      [:note, "keeping prefix volume dev-linuxbrew (no host user) — mounted by dev-snappy-linux-abc (dev container up there recreates it)", 1],
      [:spin, "Removing prefix volume dev-linuxbrew-olduser (no host user olduser)", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc_docker reaps every tag of a pinned image's repository but the lock's ref and the ones running containers back" do
    Given "a lock pinning snappy-linux at one digest; docker holds that tag, two older ones, one of them running"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    image = pinned_image("snappy-linux")
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      case args
      when ["images", image.repository, "--format", "{{.Repository}}:{{.Tag}}"]
        "#{image.repository}:#{"0" * 64}\n#{image.ref}\n#{image.repository}:#{"1" * 64}\n"
      when ["ps", "--format", "{{.Image}}"] then "#{image.repository}:#{"1" * 64}\n"
      else ""
      end
    })
    ui = RecordingUi.new
    gc = Dev::Deps::CacheGc.new(lockfile: Dev::Deps::Lockfile::EMPTY, engine: engine, ui: ui, job: nil)

    When "reaping for the lock's images"
    gc.send(:gc_docker, images: [image])

    Then "the one tag the lock does not name and no container runs is removed, a spin in the repository's frame"
    engine.runs == [["rmi", "#{image.repository}:#{"0" * 64}"]]
    ui.rows == [
      [:frame, "Images of #{image.repository}: 1 stale", 0],
      [:spin, "Removing image #{image.repository}:#{"0" * 64}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc_docker keeps to each pinned repository: another image's tags are never listed, and a project pinning none asks docker nothing" do
    Given "two pinned images, each repository holding only the lock's ref"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    linux = pinned_image("snappy-linux")
    server = pinned_image("snappy-server")
    listed = []
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      case args
      when ["images", linux.repository, "--format", "{{.Repository}}:{{.Tag}}"]
        listed << linux.repository
        "#{linux.ref}\n"
      when ["images", server.repository, "--format", "{{.Repository}}:{{.Tag}}"]
        listed << server.repository
        "#{server.ref}\n"
      else ""
      end
    })
    gc = Dev::Deps::CacheGc.new(ui: RecordingUi.new, lockfile: Dev::Deps::Lockfile::EMPTY, engine: engine, job: nil)

    When "reaping for both, then for none"
    gc.send(:gc_docker, images: [linux, server])
    gc.send(:gc_docker, images: [])

    Then "each repository was listed once, nothing removed, and the empty set touched docker not at all"
    listed == [linux.repository, server.repository]
    engine.runs.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gc hands the images through to gc_docker beside the tree sweep" do
    Given "a lock, one pinned image, and an engine that records what it was asked"
    dir = Dir.mktmpdir("dev-cache-gc-test-")
    lockfile = lock_engine(version: "5.6.1-css-83")
    image = pinned_image("snappy-linux")
    engine = FakeContainerEngine.new
    gc = Dev::Deps::CacheGc.new(ui: RecordingUi.new, lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir, job: nil),
      engine: engine, job: nil)

    When
    gc.gc(images: [image])

    Then "the pinned image's repository was listed for stale tags"
    engine.captures.include?(["images", image.repository, "--format", "{{.Repository}}:{{.Tag}}"])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A lock's image, as the gc sees it (EnvironmentImage#repository, #ref).
  def pinned_image(name)
    Dev::EnvironmentImage.from_pin(
      Dev::Deps::Dependency.new(
        name: name, integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
        metadata: {
          "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
          "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
        },
      ),
    )
  end
end

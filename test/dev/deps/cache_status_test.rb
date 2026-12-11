# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/cache_status"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "fileutils"
require "stringio"
require "tmpdir"

# Sizes without du: a fixed figure per path, nil for one it was not told.
class FixtureDiskUsage < Dev::DiskUsage
  def initialize(sizes)
    @sizes = sizes
  end

  def size(path)
    @sizes[path.to_s]
  end
end unless defined?(FixtureDiskUsage)

transform!(RSpock::AST::Transformation)
class Dev::Deps::CacheStatusTest < Minitest::Test
  DAY = 24 * 60 * 60
  ENGINE_REPO = "d3mlabs/unreal-engine"

  def setup
    @dir = Dir.mktmpdir("dev-cache-status-test-")
    @store = Dev::Deps::LocalStore.new(data_root: @dir, job: nil)
    @out = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def publish(base, version, used_days_ago:, marker: ".dev-gh-release")
    dir = File.join(@dir, base, version)
    FileUtils.mkdir_p(dir)
    path = File.join(dir, marker)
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

  def status(lockfile: Dev::Deps::Lockfile::EMPTY, ttl: Dev::CacheTtl::DEFAULT, mounts: {}, usage: nil)
    retention = Dev::Deps::TreeRetention.new(lockfile:, main_lockfile: nil, store: @store, ttl:, mounts:)
    Dev::Deps::CacheStatus.new(store: @store, retention:, ttl:, out: @out, usage:)
  end

  test "report lists every tree base by base with gc's verdict, then the tool caches" do
    Given "a rooted engine, a mounted one, a fresh one, a stale one under another base, and two tool caches"
    publish("gh/#{ENGINE_REPO}", "5.8.0-wine-8", used_days_ago: 30)
    mounted = publish("gh/#{ENGINE_REPO}", "5.8.0-wine-9", used_days_ago: 30)
    publish("steam/1690800", "v1.4.0", used_days_ago: 2, marker: ".dev-steam-build")
    publish("gh/satisfactorymodding/UnrealEngine", "5.6.1-css-87", used_days_ago: 41)
    (@store.tool_cache("bundler") / "gems").mkpath
    (@store.tool_cache("brew") / "bottle").write("b")

    When
    status(lockfile: lock_engine("5.8.0-wine-8"), mounts: { "#{mounted}/Engine" => "dev-snappy" }).report

    Then
    @out.string == <<~REPORT
      Trees (ttl 7d)
        gh/d3mlabs/unreal-engine/5.8.0-wine-8             root: this checkout's deps.lock
        gh/d3mlabs/unreal-engine/5.8.0-wine-9             mounted: dev-snappy
        gh/satisfactorymodding/UnrealEngine/5.6.1-css-87  used 41d ago — next gc removes it
        steam/1690800/v1.4.0                              used 2d ago
      Tool caches: brew, bundler  (kept unless dev cache gc --tool-caches)
    REPORT
  end

  test "with a DiskUsage every row carries its size, a size du could not read is '?', and the tool caches sum" do
    Given
    engine = publish("gh/#{ENGINE_REPO}", "5.8.0-wine-8", used_days_ago: 1)
    other = publish("steam/1690800", "v1.4.0", used_days_ago: 2, marker: ".dev-steam-build")
    (@store.tool_cache("bundler") / "gems").mkpath
    (@store.tool_cache("brew") / "bottle").write("b")
    usage = FixtureDiskUsage.new(
      engine => 67 * (1024**3),
      @store.tool_cache("bundler").to_s => 800 * (1024**2),
      @store.tool_cache("brew").to_s => 7 * (1024**2),
    )
    other # published, no size known

    When
    status(usage:).report

    Then
    @out.string == <<~REPORT
      Trees (ttl 7d)
        gh/d3mlabs/unreal-engine/5.8.0-wine-8  67 GiB  used 1d ago
        steam/1690800/v1.4.0                   ?       used 2d ago
      Tool caches: brew, bundler  807 MiB  (kept unless dev cache gc --tool-caches)
    REPORT
  end

  test "an empty store says so, and the TTL in the heading is the one judged by" do
    When
    status(ttl: Dev::CacheTtl::ZERO).report

    Then
    @out.string == "Trees (ttl 0)\n  none\nTool caches: none\n"
  end
end

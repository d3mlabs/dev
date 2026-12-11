# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/tree_retention"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::TreeRetentionTest < Minitest::Test
  DAY = 24 * 60 * 60
  NOW = Time.at(1_765_000_000)
  ENGINE_REPO = "d3mlabs/unreal-engine"

  def setup
    @dir = Dir.mktmpdir("dev-tree-retention-test-")
    @store = Dev::Deps::LocalStore.new(data_root: @dir, job: nil)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def lock_engine(version)
    Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "UnrealEngine", integration: :gh, group: :build, version:, hash: nil, metadata: { "repo" => ENGINE_REPO }),
    ])
  end

  # A published engine tree as the store would list it, last used the given days ago.
  def tree(version, used_days_ago:, leases: [])
    key = Dev::Deps::TreeKey.new(base: "~/.dev/gh/#{ENGINE_REPO}", version:, marker: ".dev-gh-release")
    Dev::Deps::PublishedTree.new(key:, path: @store.tree_path(key), last_used_at: NOW - (used_days_ago * DAY), leases:)
  end

  def lease(holder, held_seconds_ago: 0)
    Dev::Deps::TreeLease.new(holder:, path: Pathname("/unused"), held_at: NOW - held_seconds_ago)
  end

  def build_retention(lockfile: Dev::Deps::Lockfile::EMPTY, main_lockfile: nil, ttl: Dev::CacheTtl::DEFAULT, mounts: {})
    Dev::Deps::TreeRetention.new(lockfile:, main_lockfile:, store: @store, ttl:, mounts:, now: NOW)
  end

  test "a lock's tree is a root, labelled by which lock names it: #{label}" do
    Given "this checkout pinning v1 and main pinning v2, or both the same"
    retention = build_retention(lockfile: lock_engine(this), main_lockfile: main && lock_engine(main))

    When
    verdict = retention.verdict(tree(version, used_days_ago: 400))

    Then
    verdict.kind == :root
    verdict.to_s == "root: #{label}"

    Where
    this | main | version | label
    "v1" | "v2" | "v1"    | "this checkout's deps.lock"
    "v1" | "v2" | "v2"    | "the default branch's deps.lock"
    "v1" | "v1" | "v1"    | "this checkout's and the default branch's deps.lock"
    "v1" | nil  | "v1"    | "this checkout's deps.lock"
  end

  test "the reasons rank: root before mounted before leased before used, and the detail names the holder" do
    Given "one tree that is rooted, mounted and leased; one mounted and leased; one leased; one merely used"
    rooted = tree("v1", used_days_ago: 1, leases: [lease("acme-widget-7-1-build")])
    mounted = tree("v2", used_days_ago: 1, leases: [lease("acme-widget-7-1-build")])
    leased = tree("v3", used_days_ago: 1, leases: [lease("acme-widget-9-1-build", held_seconds_ago: 60), lease("acme-widget-8-1-build", held_seconds_ago: 120)])
    used = tree("v4", used_days_ago: 2)
    mounts = { rooted.path.to_s => "dev-a", "#{mounted.path}/Engine" => "dev-b" }
    retention = build_retention(lockfile: lock_engine("v1"), mounts:)

    Expect
    retention.verdict(rooted).to_s == "root: this checkout's deps.lock"
    retention.verdict(mounted).to_s == "mounted: dev-b"
    retention.verdict(leased).to_s == "leased: acme-widget-8-1-build" # the longest-held lease names the holder
    retention.verdict(used).to_s == "used 2d ago"
    [rooted, mounted, leased, used].all? { |candidate| retention.verdict(candidate).kept? }
  end

  test "a lease past its age holds nothing, and a tree past the TTL with no other reason is stale" do
    Given "a tree leased a day and a half ago and unused for a month, beside one used within the TTL"
    dead = tree("v1", used_days_ago: 30, leases: [lease("acme-widget-1-1-build", held_seconds_ago: 36 * 60 * 60)])
    fresh = tree("v2", used_days_ago: 6)
    retention = build_retention

    When
    stale = retention.verdict(dead)
    kept = retention.verdict(fresh)

    Then
    !stale.kept?
    stale.to_s == "used 30d ago — next gc removes it"
    kept.kept?
    kept.to_s == "used 6d ago"
  end

  test "a zero TTL leaves only roots and in-use trees kept" do
    Given
    retention = build_retention(lockfile: lock_engine("v1"), ttl: Dev::CacheTtl::ZERO)

    Expect
    retention.verdict(tree("v1", used_days_ago: 1)).kept?
    !retention.verdict(tree("v2", used_days_ago: 1)).kept?
  end

  test "age spells a span in the largest unit under a day, then days: #{seconds}" do
    Expect
    Dev::Deps::TreeRetention.age(seconds) == text

    Where
    seconds        | text
    0              | "0m"
    59 * 60        | "59m"
    3600           | "1h"
    23 * 3600      | "23h"
    DAY            | "1d"
    (41 * DAY) + 7 | "41d"
  end
end

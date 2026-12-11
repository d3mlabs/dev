# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/local_store"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::LocalStoreTest < Minitest::Test
  test "tree_path re-roots a ~/.dev base onto the data root and keys by version" do
    Given "a store over a throwaway data root"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)

    Expect "the would-be path, whether or not anything is published there"
    store.tree_path(key(base: "~/.dev/engines/ue", version: "5.6.1")) == Pathname(root) / "engines/ue/5.6.1"
    store.tree_path(key(base: "/opt/engines/ue", version: "5.6.1")) == Pathname("/opt/engines/ue/5.6.1")
    store.tree(key(base: "~/.dev/engines/ue", version: "5.6.1")).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree stages on the base's filesystem, stamps the marker and publishes atomically" do
    Given "a store and a key nothing is published for"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/engines/ue", version: "5.6.1")
    staging_seen = nil

    When "publishing a tree built inside the yielded staging dir"
    published = store.publish_tree(tree_key) do |staging|
      staging_seen = staging
      (staging / "Engine").mkpath
      (staging / "Engine/Build.version").write("5.6.1")
      staging
    end

    Then "the tree is published at its path with the marker recording the version, staging is gone"
    published == Pathname(root) / "engines/ue/5.6.1"
    store.tree(tree_key) == published
    (published / "Engine/Build.version").read == "5.6.1"
    (published / Dev::Deps::TreeKey::DEFAULT_MARKER).read == "5.6.1"
    staging_seen.to_s.start_with?("#{root}/engines/ue/.staging-")
    !staging_seen.exist?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree publishes the subdirectory the block hands back" do
    Given "a store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/engines/ue", version: "5.6.1")

    When "the block builds in a scratch area and returns the finished subtree"
    published = store.publish_tree(tree_key) do |staging|
      (staging / "archives").mkpath
      (staging / "extracted").mkpath
      (staging / "extracted/payload").write("x")
      staging / "extracted"
    end

    Then "only the subtree is published; the scratch siblings never reach the version dir"
    (published / "payload").read == "x"
    !(published / "archives").exist?
    !(published / "extracted").exist?
    store.tree(tree_key) == published

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree leaves nothing behind when the block raises" do
    Given "a store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/engines/ue", version: "5.6.1")

    When "the build fails mid-way"
    store.publish_tree(tree_key) do |staging|
      (staging / "half").write("x")
      raise "download failed"
    end

    Then "the error propagates, nothing is published and no staging remains"
    raises RuntimeError
    store.tree(tree_key).nil?
    Dir.children(Pathname(root) / "engines/ue") == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree refuses a directory outside staging and leaves it alone" do
    Given "a store and a directory that is not staging"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    elsewhere = Pathname(root) / "elsewhere"
    elsewhere.mkpath
    (elsewhere / "payload").write("x")

    When "the block hands back that directory"
    store.publish_tree(key(base: "~/.dev/engines/ue", version: "5.6.1")) { |_staging| elsewhere }

    Then "the publish is refused; the directory is untouched and nothing was published"
    raises Dev::Deps::ArtifactStore::PublishOutsideStagingError
    (elsewhere / "payload").read == "x"
    store.tree_versions("~/.dev/engines/ue") == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree is first-writer-wins: an already-published version is never replaced" do
    Given "a published version"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/engines/ue", version: "5.6.1")
    store.publish_tree(tree_key) do |staging|
      (staging / "payload").write("first")
      staging
    end

    When "a concurrent publisher finishes second"
    published = store.publish_tree(tree_key) do |staging|
      (staging / "payload").write("second")
      staging
    end

    Then "the first publication stands and the second's staging is cleaned up"
    (published / "payload").read == "first"
    Dir.children(Pathname(root) / "engines/ue") == ["5.6.1"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree replaces a destination that is not a publication: a tree without its marker" do
    Given "a version dir left by an earlier publisher that never stamped its marker"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/engines/ue", version: "5.6.1")
    stale = store.tree_path(tree_key)
    (stale / "lib").mkpath
    (stale / "lib/old").write("stale")

    When "a publisher finishes"
    published = store.publish_tree(tree_key) do |staging|
      (staging / "payload").write("fresh")
      staging
    end

    Then "the fresh tree stands at the path, the stale one is gone, and the version reads as published"
    store.tree(tree_key) == published
    (published / "payload").read == "fresh"
    !(published / "lib").exist?
    Dir.children(Pathname(root) / "engines/ue") == ["5.6.1"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree replaces a destination whose marker names another version" do
    Given "a version dir whose marker disagrees with its path (dev#958)"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/gh/d3mlabs/ai-flow", version: "1.1.2", marker: ".dev-gh-release")
    stale = store.tree_path(tree_key)
    (stale / "exe").mkpath
    (stale / ".dev-gh-release").write("1.1.1\n")

    When "a publisher finishes"
    published = store.publish_tree(tree_key) do |staging|
      (staging / "exe").mkpath
      (staging / "exe/ai-flow").write("fresh")
      staging
    end

    Then "the fresh tree is published under a marker that matches"
    store.tree(tree_key) == published
    (published / "exe/ai-flow").read == "fresh"
    (published / ".dev-gh-release").read == "1.1.2"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "publish_tree refuses, naming the path, when what is there is not a publication and cannot be replaced" do
    Given "a version dir that is not a publication and that this process cannot empty (dev#963)"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root)
    tree_key = key(base: "~/.dev/gh/d3mlabs/ai-flow", version: "v1.1.5", marker: ".dev-gh-release")
    stale = store.tree_path(tree_key)
    (stale / "exe").mkpath
    (stale / "exe/ai-flow").write("stale")
    FileUtils.chmod(0o555, stale)

    When "a publisher finishes"
    store.publish_tree(tree_key) do |staging|
      (staging / "exe").mkpath
      (staging / "exe/ai-flow").write("fresh")
      staging
    end

    Then "the publish is refused naming the path; nothing reads as published and no staging remains"
    error = raises Dev::Deps::ArtifactStore::TreeNotPublishedError
    error.message.include?(stale.to_s)
    error.message.include?(".dev-gh-release recording v1.1.5")
    store.tree(tree_key).nil?
    Dir.children(Pathname(root) / "gh/d3mlabs/ai-flow") == ["v1.1.5"]

    Cleanup
    FileUtils.chmod(0o755, stale)
    FileUtils.rm_rf(root)
  end

  test "tree honours the key's marker name, so legacy integration markers stay valid" do
    Given "a version dir published by an older dev under the gh marker name"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    legacy = Pathname(root) / "engines/ue/5.6.1"
    legacy.mkpath
    (legacy / ".dev-gh-release").write("5.6.1\n")

    Expect "found under its marker, invisible under the default, and a stale marker never matches"
    store.tree(key(base: "~/.dev/engines/ue", version: "5.6.1", marker: ".dev-gh-release")) == legacy
    store.tree(key(base: "~/.dev/engines/ue", version: "5.6.1")).nil?
    store.tree(key(base: "~/.dev/engines/ue", version: "5.6.2", marker: ".dev-gh-release")).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a platform-keyed tree lives under a platform segment, apart from other platforms' builds" do
    Given "a store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)

    Expect "the platform between base and version"
    store.tree_path(key(base: "~/.dev/ruby", version: "4.0.6", platform: "linux-x86_64")) ==
      Pathname(root) / "ruby/linux-x86_64/4.0.6"
    store.tree_path(key(base: "~/.dev/ruby", version: "4.0.6", platform: "darwin-arm64")) ==
      Pathname(root) / "ruby/darwin-arm64/4.0.6"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "tree_versions lists published versions only; remove_stale_staging sweeps staging older than the cutoff, anywhere in the store" do
    Given "two published versions, a staging dir from a dead publisher, one from a live one, and a stray file"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    base = Pathname(root) / "engines/ue"
    %w[5.6.1 5.6.2].each do |version|
      store.publish_tree(key(base: "~/.dev/engines/ue", version:)) { |staging| staging }
    end
    dead = base / ".staging-123-abcd"
    dead.mkpath
    File.utime(Time.now - 7200, Time.now - 7200, dead)
    live = Pathname(root) / "gh/acme/widget/.staging-456-ef01"
    live.mkpath
    (base / "notes.txt").write("x")

    When "sweeping what is older than an hour"
    removed = store.remove_stale_staging(before: Time.now - 3600)

    Then "versions are the published dirs; the dead staging is gone, the live one and the file untouched"
    store.tree_versions("~/.dev/engines/ue").sort == ["5.6.1", "5.6.2"]
    removed == [dead]
    !dead.exist?
    live.exist?
    (base / "notes.txt").exist?
    store.tree_versions("~/.dev/engines/nope") == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "trees enumerates every published tree under the data root, each addressable by its key, and nothing else" do
    Given "trees of several integrations at several depths, a platform-keyed one, plus the things that are not trees"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    engine = key(base: "~/.dev/gh/d3mlabs/unreal-engine", version: "5.8.0", marker: ".dev-gh-release")
    tool = key(base: "~/.dev/gh/SteamRE/DepotDownloader", version: "3.4.0", marker: ".dev-gh-release", platform: "linux-x86_64")
    venv = key(base: "~/.dev/venv/snappy", version: "python@3.13", marker: ".dev-venv", platform: "host")
    [engine, tool, venv].each { |tree_key| store.publish_tree(tree_key) { |staging| staging } }
    store.workdir(key(base: "~/.dev/gems/snappy", version: "ruby@4.0.6", platform: "host"))
    (Pathname(root) / "gems/snappy/host/ruby@4.0.6/gems/rake-13.0/lib").mkpath
    store.tool_cache("bundler")
    (Pathname(root) / "cache/gh").mkpath
    (Pathname(root) / "cache/gh/blob.zip").write("zip")
    (Pathname(root) / "gh/acme/.staging-1-ab").mkpath
    (Pathname(root) / "gh/acme/half-extracted/Engine").mkpath

    When "enumerating"
    trees = store.trees.sort_by { |tree| tree.path.to_s }

    Then "the three publications, by key, path and version; workdirs, caches, staging and a markerless dir are not trees"
    trees.map { |tree| tree.path } == [
      Pathname(root) / "gh/SteamRE/DepotDownloader/linux-x86_64/3.4.0",
      Pathname(root) / "gh/d3mlabs/unreal-engine/5.8.0",
      Pathname(root) / "venv/snappy/host/python@3.13",
    ]
    trees.map(&:version) == ["3.4.0", "5.8.0", "python@3.13"]
    trees.all? { |tree| store.tree_path(tree.key) == tree.path && store.tree(tree.key) == tree.path }
    trees.map { |tree| tree.key.marker } == [".dev-gh-release", ".dev-gh-release", ".dev-venv"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a tree's last use is its marker's mtime: set at publish, refreshed when the tree is found by key" do
    Given "a tree published an hour ago"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/engines/ue", version: "5.6.1")
    published = store.publish_tree(tree_key) { |staging| staging }
    hour_ago = Time.now - 3600
    File.utime(hour_ago, hour_ago, published / tree_key.marker)
    before = store.trees.fetch(0).last_used_at

    When "the tree is bound again"
    store.tree(tree_key)

    Then "its last use moved from the publish to now; the marker still names the version"
    (before - hour_ago).abs < 2
    store.trees.fetch(0).last_used_at > Time.now - 5
    (published / tree_key.marker).read == "5.6.1"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a directory the store cannot read is skipped by the walk, and a tree whose dir refuses the lease still binds" do
    Given "a published tree beside a base the process may not read, and a job store over a tree whose dir is read-only"
    root = Dir.mktmpdir("local-store-")
    skip "chmod is advisory for root" if Process.uid.zero?
    plain = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    readable = key(base: "~/.dev/engines/ue", version: "5.6.1")
    plain.publish_tree(readable) { |staging| staging }
    sealed = key(base: "~/.dev/engines/sealed", version: "1.0")
    sealed_path = plain.publish_tree(sealed) { |staging| staging }
    job = Dev::ActionsJob.new(run_id: "123", attempt: "1", name: "build", repository: "acme/widget")
    in_job = Dev::Deps::LocalStore.new(data_root: root, job: job)
    File.chmod(0o555, sealed_path)
    unreadable = File.join(root, "engines", "dark")
    FileUtils.mkdir_p(File.join(unreadable, "2.0"))
    File.chmod(0o000, unreadable)

    When "walking the store and binding the read-only tree from the job"
    listed = plain.trees.map(&:version)
    bound = in_job.tree(sealed)

    Then "the unreadable base contributes nothing and raises nothing; the bind answers the path with no lease written"
    listed.sort == ["1.0", "5.6.1"]
    bound == sealed_path
    plain.trees.find { |tree| tree.version == "1.0" }.leases == []

    Cleanup
    File.chmod(0o755, unreadable)
    File.chmod(0o755, sealed_path)
    FileUtils.rm_rf(root)
  end

  test "a store serving a job leases the trees it binds and publishes to that job; one without a job leases nothing" do
    Given "two stores over one data root, one in a job"
    root = Dir.mktmpdir("local-store-")
    job = Dev::ActionsJob.new(run_id: "123", attempt: "1", name: "build", repository: "acme/widget")
    in_job = Dev::Deps::LocalStore.new(data_root: root, job: job)
    plain = Dev::Deps::LocalStore.new(data_root: root, job: nil) # explicit: under CI the default is the running job
    published_key = key(base: "~/.dev/engines/ue", version: "5.6.1")
    bound_key = key(base: "~/.dev/engines/ue", version: "5.6.0")
    plain.publish_tree(bound_key) { |staging| staging }

    When "the job publishes one tree and binds another; the plain store binds the first"
    in_job.publish_tree(published_key) { |staging| staging }
    in_job.tree(bound_key)
    plain.tree(published_key)

    Then "both trees carry one lease, the job's, held now; the plain store added none"
    leases = plain.trees.sort_by { |tree| tree.version }.map(&:leases)
    leases.map { |held| held.map(&:holder) } == [["acme-widget-123-1-build"], ["acme-widget-123-1-build"]]
    leases.flatten.all? { |lease| lease.held_at > Time.now - 5 }
    leases.flatten.map { |lease| lease.path.basename.to_s }.uniq == [".dev-lease-acme-widget-123-1-build"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "release_leases drops one holder's leases everywhere and leaves other holders' in place" do
    Given "two jobs holding trees, one tree held by both"
    root = Dir.mktmpdir("local-store-")
    build = Dev::ActionsJob.new(run_id: "1", attempt: "1", name: "build", repository: "acme/widget")
    test_job = Dev::ActionsJob.new(run_id: "2", attempt: "1", name: "test", repository: "acme/widget")
    build_store = Dev::Deps::LocalStore.new(data_root: root, job: build)
    test_store = Dev::Deps::LocalStore.new(data_root: root, job: test_job)
    shared = key(base: "~/.dev/engines/ue", version: "5.6.1")
    build_only = key(base: "~/.dev/engines/ue", version: "5.6.0")
    build_store.publish_tree(shared) { |staging| staging }
    build_store.publish_tree(build_only) { |staging| staging }
    test_store.tree(shared)

    When "the build job releases"
    released = build_store.release_leases(build.lease_holder)

    Then "its two leases are gone, the test job's remains, and the trees are untouched"
    released == 2
    build_store.trees.sort_by(&:version).map { |tree| tree.leases.map(&:holder) } == [[], ["acme-widget-2-1-test"]]
    build_store.trees.size == 2

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "remove_tree deletes one version and leaves its siblings" do
    Given "two published versions"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    %w[5.6.1 5.6.2].each do |version|
      store.publish_tree(key(base: "~/.dev/engines/ue", version:)) { |staging| staging }
    end

    When "removing one"
    store.remove_tree(key(base: "~/.dev/engines/ue", version: "5.6.1"))

    Then
    store.tree_versions("~/.dev/engines/ue") == ["5.6.2"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "build_tree yields the final path for a build that bakes its destination, and the marker lands last" do
    Given "a store and a platform-keyed ruby key"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/ruby", version: "4.0.6", platform: "linux-x86_64", marker: ".dev-ruby")
    seen_during_build = nil

    When "building in place"
    published = store.build_tree(tree_key) do |dir|
      seen_during_build = store.tree(tree_key)
      (dir / "bin").mkpath
      (dir / "bin" / "ruby").write("#!/bin/sh\n")
    end

    Then "the block built straight into the tree's final path, unpublished until it returned"
    published == Pathname(root) / "ruby/linux-x86_64/4.0.6"
    seen_during_build.nil?
    store.tree(tree_key) == published
    (published / ".dev-ruby").read == "4.0.6"
    (published / "bin" / "ruby").file?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "build_tree starts clean: a half-built, markerless tree from an earlier failure is removed first" do
    Given "a markerless leftover at the tree's path"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/ruby", version: "4.0.6", platform: "linux-x86_64")
    leftover = store.tree_path(tree_key)
    leftover.mkpath
    (leftover / "stale").write("x")

    When "building again"
    store.build_tree(tree_key) { |dir| (dir / "fresh").write("y") }

    Then "only the new build is there"
    !(leftover / "stale").exist?
    (leftover / "fresh").file?
    store.tree(tree_key) == leftover

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "build_tree leaves no marker when the block raises, so the tree reads as unpublished" do
    Given "a store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/ruby", version: "4.0.6", platform: "linux-x86_64")

    When "the build fails"
    begin
      store.build_tree(tree_key) do |dir|
        (dir / "partial").write("z")
        raise "compiler exploded"
      end
    rescue RuntimeError
      nil
    end

    Then
    store.tree(tree_key).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "build_tree is a no-op when the version is already published" do
    Given "a published tree"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/ruby", version: "4.0.6", platform: "linux-x86_64")
    store.build_tree(tree_key) { |dir| (dir / "first").write("1") }
    built_again = false

    When "building the same key"
    store.build_tree(tree_key) { |_dir| built_again = true }

    Then "the block never ran and the first build stands"
    !built_again
    (store.tree(tree_key) / "first").file?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "workdir is a platform-keyed directory the caller mutates in place: created on first use, kept after" do
    Given "a store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    tree_key = key(base: "~/.dev/gems", version: "4.0.6", platform: "linux-x86_64")

    When "asking for the workdir twice, writing in between"
    first = store.workdir(tree_key)
    (first / "gems").mkpath
    second = store.workdir(tree_key)

    Then "one directory, under the platform segment, with its contents intact"
    first == Pathname(root) / "gems/linux-x86_64/4.0.6"
    second == first
    (second / "gems").directory?
    store.tree(tree_key).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "blobs: put_blob takes ownership of the file, blob finds it under the data root's cache" do
    Given "a store and a downloaded file"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    download = Pathname(root) / "download.zip"
    download.write("zip bytes")
    blob_key = "ficsit/SML-3.12.0-LinuxServer-abc.zip"

    When "storing it"
    File.open(download, "rb") { |file| store.put_blob(blob_key, file) }

    Then "the blob is addressable, the source is gone, a missing key is nil"
    store.blob(blob_key) == Pathname(root) / "cache" / blob_key
    store.blob(blob_key).read == "zip bytes"
    store.blob_path("ficsit/missing.zip") == Pathname(root) / "cache/ficsit/missing.zip"
    store.blob("ficsit/missing.zip").nil?
    !download.exist?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "tool caches: a directory dev hands to a tool — created on first use, kept after, named by tool" do
    Given "a store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)

    When "asking for a tool's cache twice, the tool writing in between"
    first = store.tool_cache("bundler")
    (first / "gems" / "rake-13.0.0.gem").dirname.mkpath
    (first / "gems" / "rake-13.0.0.gem").write("gem bytes")
    second = store.tool_cache("bundler")

    Then "one directory under the data root's tool-caches, contents intact, listed by name"
    first == Pathname(root) / "tool-caches" / "bundler"
    first.directory?
    second == first
    (second / "gems" / "rake-13.0.0.gem").read == "gem bytes"
    store.tool_caches == ["bundler"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "tool caches: remove_tool_cache drops the whole directory; an absent one is a no-op" do
    Given "a store with two tool caches"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)
    (store.tool_cache("brew") / "bottle.tar.gz").write("bottle")
    store.tool_cache("pip")

    When "removing one, and one that was never created"
    store.remove_tool_cache("brew")
    store.remove_tool_cache("luarocks")

    Then "only the other remains"
    store.tool_caches == ["pip"]
    !(Pathname(root) / "tool-caches" / "brew").exist?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "tool caches: none yet lists empty rather than failing on the missing directory" do
    Given "a fresh store"
    root = Dir.mktmpdir("local-store-")
    store = Dev::Deps::LocalStore.new(data_root: root, job: nil)

    Expect
    store.tool_caches == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the default store resolves its root the way every dev-managed path does" do
    Given "no explicit root"
    store = Dev::Deps::LocalStore.new

    Expect "the data root resolution, not a hardcoded home"
    store.blob_path("x") == Pathname(Dev::DataRoot.path) / "cache/x"
  end

  private

  def key(base:, version:, marker: Dev::Deps::TreeKey::DEFAULT_MARKER, platform: nil)
    Dev::Deps::TreeKey.new(base:, version:, marker:, platform:)
  end
end

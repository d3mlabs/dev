# typed: false
# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "dev/plan/merge_base"

transform!(RSpock::AST::Transformation)
class Dev::Plan::MergeBaseTest < Minitest::Test
  REPO = "d3mlabs/demo"

  test "a base is the remote body at one sync: two syncs of one issue coexist" do
    Given "a state dir"
    dir = Dir.mktmpdir("merge-base-test-")
    base = Dev::Plan::MergeBase.new(state_dir: dir)

    When "two checkouts record the same issue at different sync points"
    base.write(REPO, 7, "first\n", synced_at: "2026-12-24T10:00:00Z")
    base.write(REPO, 7, "second\n", synced_at: "2026-12-24T11:00:00Z")

    Then "each sync point reads its own body, and an unknown one reads nothing"
    base.read(REPO, 7, synced_at: "2026-12-24T10:00:00Z") == "first\n"
    base.read(REPO, 7, synced_at: "2026-12-24T11:00:00Z") == "second\n"
    base.read(REPO, 7, synced_at: "2026-12-24T12:00:00Z").nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a base without a sync point is never read, and the first write at its issue removes it" do
    Given "a state dir holding the one-file-per-issue layout"
    dir = Dir.mktmpdir("merge-base-test-")
    legacy = File.join(dir, "d3mlabs-demo-7.md")
    File.write(legacy, "legacy\n")
    base = Dev::Plan::MergeBase.new(state_dir: dir)

    When "the issue is read at a sync point, then written at one"
    before = base.read(REPO, 7, synced_at: "2026-12-24T10:00:00Z")
    base.write(REPO, 7, "keyed\n", synced_at: "2026-12-24T10:00:00Z")

    Then "the read found nothing; the legacy file is gone; the recorded sync point reads"
    before.nil?
    !File.exist?(legacy)
    base.read(REPO, 7, synced_at: "2026-12-24T10:00:00Z") == "keyed\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "writing a sync point removes the issue's other bases past the cache TTL and keeps the younger ones and other issues'" do
    Given "an issue with a base eight days old and one a day old, and another issue's base eight days old"
    dir = Dir.mktmpdir("merge-base-test-")
    now = Time.utc(2026, 12, 24, 12)
    base = Dev::Plan::MergeBase.new(state_dir: dir)
    base.write(REPO, 7, "old\n", synced_at: "2026-12-16T10:00:00Z")
    base.write(REPO, 7, "young\n", synced_at: "2026-12-23T10:00:00Z")
    base.write(REPO, 8, "other\n", synced_at: "2026-12-16T10:00:00Z")
    File.utime(now - (8 * 86_400), now - (8 * 86_400), base.path_for(REPO, 7, synced_at: "2026-12-16T10:00:00Z"))
    File.utime(now - 86_400, now - 86_400, base.path_for(REPO, 7, synced_at: "2026-12-23T10:00:00Z"))
    File.utime(now - (8 * 86_400), now - (8 * 86_400), base.path_for(REPO, 8, synced_at: "2026-12-16T10:00:00Z"))

    When "a new sync point is written for the first issue"
    base.write(REPO, 7, "new\n", synced_at: "2026-12-24T11:00:00Z", now: now)

    Then
    base.read(REPO, 7, synced_at: "2026-12-16T10:00:00Z").nil?
    base.read(REPO, 7, synced_at: "2026-12-23T10:00:00Z") == "young\n"
    base.read(REPO, 7, synced_at: "2026-12-24T11:00:00Z") == "new\n"
    base.read(REPO, 8, synced_at: "2026-12-16T10:00:00Z") == "other\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the path carries the issue and the sync point, with no characters a filesystem refuses" do
    Given
    base = Dev::Plan::MergeBase.new(state_dir: "/state")

    Expect
    base.path_for(REPO, 7, synced_at: "2026-12-24T10:00:00Z") == "/state/d3mlabs-demo-7@2026-12-24T10-00-00Z.md"
  end
end

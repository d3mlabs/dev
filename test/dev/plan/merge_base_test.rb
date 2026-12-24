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

  test "a base written before sync points were recorded is read for any sync point, and replaced by the first write" do
    Given "a state dir holding the one-file-per-issue layout"
    dir = Dir.mktmpdir("merge-base-test-")
    legacy = File.join(dir, "d3mlabs-demo-7.md")
    File.write(legacy, "legacy\n")
    base = Dev::Plan::MergeBase.new(state_dir: dir)

    When "the legacy base is read at a sync point, then a sync point is recorded"
    before = base.read(REPO, 7, synced_at: "2026-12-24T10:00:00Z")
    base.write(REPO, 7, "keyed\n", synced_at: "2026-12-24T10:00:00Z")

    Then "the legacy base answered the read; it is gone and only the recorded sync point reads"
    before == "legacy\n"
    !File.exist?(legacy)
    base.read(REPO, 7, synced_at: "2026-12-24T10:00:00Z") == "keyed\n"
    base.read(REPO, 7, synced_at: "2026-12-24T11:00:00Z").nil?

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

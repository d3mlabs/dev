# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# The sync over its roles: the commit and the branches are doubles whose
# calls are each test's interactions; the triggers read real workflow
# files under a temp root. One test runs against a real checkout with a
# bare origin, for the order the roles are called in — the push before
# the block, the delete after.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::SnapshotSyncTest < Minitest::Test
  include SorbetHelper

  SHA = "5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e"
  BRANCH = Dev::Lifecycle::SnapshotBranch
  BRANCHES = Dev::Lifecycle::SnapshotBranches

  def setup
    @root = Pathname(Dir.mktmpdir("snapshot-sync-"))
    @commit = typed_mock(Dev::Lifecycle::SnapshotCommit)
    @branches = typed_mock(BRANCHES)
    @out = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def sync(root: @root, out: @out)
    Dev::Lifecycle::SnapshotSync.new(root:, commit: @commit, branches: @branches, out:)
  end

  def write_workflow(root, on_block)
    dir = root / ".github" / "workflows"
    dir.mkpath
    (dir / "ci.yml").write("name: CI\n#{on_block}jobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps: []\n")
  end

  test "sync is one path whatever the tree's state: the commit made, pushed on a branch minted for the runner, the block run with the snapshot, the branch deleted; the block's value is sync's" do
    Given "a filtered workflow"
    write_workflow(@root, "on:\n  push:\n    branches: [main]\n")
    seen = nil

    When
    result = sync.sync(runner: "cellbound-3d") do |snapshot|
      seen = snapshot
      :dispatched
    end

    Then
    1 * @commit.create >> SHA
    1 * @branches.push(SHA, instance_of(BRANCH))
    1 * @branches.delete(instance_of(Array))
    result == :dispatched
    seen.sha == SHA
    seen.branch.runner == "cellbound-3d"
    seen.branch.name.start_with?("dev/build/cellbound-3d/")
    seen.ref == seen.branch.ref
    @out.string.empty?
  end

  test "the branch is deleted when the block raises, and the error is the block's" do
    Given
    error_class = Class.new(RuntimeError)

    When
    sync.sync(runner: "box") { |_snapshot| raise error_class, "the run failed" }

    Then
    1 * @commit.create >> SHA
    1 * @branches.push(SHA, instance_of(BRANCH))
    1 * @branches.delete(instance_of(Array))
    error = raises(error_class)
    error.message == "the run failed"
  end

  test "an unfiltered push trigger refuses before anything is committed or pushed" do
    Given "a checkout whose CI runs on every push"
    write_workflow(@root, "on: push\n")
    ran = false

    When
    sync.sync(runner: "box") { |_snapshot| ran = true }

    Then
    0 * @commit.create
    0 * @branches.push
    raises(Dev::Lifecycle::WorkflowTriggers::UnfilteredPushTriggerError)
    !ran
  end

  test "a runner label that cannot name a branch refuses before anything is committed or pushed" do
    When
    sync.sync(runner: "a/b") { |_snapshot| nil }

    Then
    0 * @commit.create
    0 * @branches.push
    raises(BRANCH::InvalidRunnerLabelError)
  end

  test "a push the origin refuses is the branches' PushError: the block never runs, and there is no branch to delete" do
    Given
    ran = false
    refusal = BRANCHES::PushError.new("could not push the snapshot to origin as dev/build/box/x: no")

    When
    sync.sync(runner: "box") { |_snapshot| ran = true }

    Then
    1 * @commit.create >> SHA
    1 * @branches.push(SHA, instance_of(BRANCH)) >> raises(refusal)
    0 * @branches.delete
    raises(BRANCHES::PushError)
    !ran
  end

  test "a delete the origin refuses is reported with the prune as the fallback, and the block's result stands" do
    Given
    refusal = BRANCHES::DeleteError.new("could not delete dev/build/box/x from origin: denied")

    When
    result = sync.sync(runner: "box") { |snapshot| snapshot.branch }

    Then
    1 * @commit.create >> SHA
    1 * @branches.push(SHA, instance_of(BRANCH))
    1 * @branches.delete(instance_of(Array)) >> raises(refusal)
    result.is_a?(BRANCH)
    @out.string == "could not delete dev/build/box/x from origin: denied; `dev cache gc` prunes it after 7 days\n"
  end

  test "against a real checkout: the snapshot of the dirty tree is on origin for the block's duration and gone after, the checkout as it was" do
    Given "a checkout with an uncommitted change, a filtered workflow and a bare origin"
    root, origin = checkout_with_origin
    write_workflow(root, "on:\n  push:\n    branches: [main]\n")
    (root / "a.txt").write("changed\n")
    seen_on_remote = nil
    seen = nil

    When
    result = Dev::Lifecycle::SnapshotSync.new(root:, out: @out).sync(runner: "cellbound-3d") do |snapshot|
      seen = snapshot
      seen_on_remote = remote_heads(origin)
      :dispatched
    end

    Then "the block ran with the pushed snapshot and returned through sync; the branch is gone after, the checkout as it was"
    result == :dispatched
    seen_on_remote.fetch(seen.branch.ref) == seen.sha
    Dev::Lifecycle::Git.new(root: origin).capture(["show", "#{seen.sha}:a.txt"]) == "changed\n"
    remote_heads(origin).keys == ["refs/heads/main"]
    (root / "a.txt").read == "changed\n"
    Dev::Lifecycle::Git.new(root:).capture(["status", "--porcelain"]).lines.map(&:strip) == ["M a.txt", "?? .github/"]
  end

  private

  def checkout_with_origin
    origin = @root / "origin.git"
    root = @root / "checkout"
    Dev::Lifecycle::Git.new(root: @root).capture(["init", "-q", "--bare", origin.to_s])
    root.mkpath
    git = Dev::Lifecycle::Git.new(root:)
    git.capture(["init", "-q", "-b", "main"])
    (root / "a.txt").write("a\n")
    git.capture(["add", "a.txt"])
    git.capture(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one"])
    git.capture(["remote", "add", "origin", origin.to_s])
    git.capture(["push", "-q", "-u", "origin", "main"])
    [root, origin]
  end

  def remote_heads(origin)
    Dev::Lifecycle::Git.new(root: origin).capture(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/"])
      .lines.to_h { |line| line.strip.split(" ", 2) }
  end
end

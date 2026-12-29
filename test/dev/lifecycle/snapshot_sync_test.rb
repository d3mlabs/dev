# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# The sync step's ordering over its three roles scripted — the workflow
# triggers asked first, the commit made, the branch pushed, handed over
# and deleted however the block returns — and two tests over a real
# checkout with a bare origin for the verdicts that are git's own: the
# dirty tree reachable on the remote for the block's duration, and the
# branch gone after a block that raised.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::SnapshotSyncTest < Minitest::Test
  include SorbetHelper

  SHA = "a3f1c2d4e5b6978801234567890abcdef1234567"
  ROOT = Pathname("/proj")

  test "over a real origin, sync pushes a snapshot of the dirty tree for the block's duration and deletes the branch after" do
    Given "a checkout with an uncommitted change, a filtered workflow and a bare origin"
    workspace = Pathname(Dir.mktmpdir("snapshot-sync-"))
    root, origin = checkout_with_origin(workspace)
    write_workflow(root, "on:\n  push:\n    branches: [main]\n")
    (root / "a.txt").write("changed\n")
    seen_on_remote = nil
    seen = nil

    When
    result = Dev::Lifecycle::SnapshotSync.new(root:, out: StringIO.new).sync(runner: "cellbound-3d") do |snapshot|
      seen = snapshot
      seen_on_remote = remote_heads(origin)
      :dispatched
    end

    Then "the block ran with the pushed snapshot and returned through sync; the branch is gone after, the checkout as it was"
    result == :dispatched
    seen.branch.runner == "cellbound-3d"
    seen.branch.name.start_with?("dev/build/cellbound-3d/")
    seen_on_remote.fetch(seen.branch.ref) == seen.sha
    Dev::Lifecycle::Git.new(root: origin).capture(["show", "#{seen.sha}:a.txt"]) == "changed\n"
    remote_heads(origin).keys == ["refs/heads/main"]
    (root / "a.txt").read == "changed\n"
    Dev::Lifecycle::Git.new(root:).capture(["status", "--porcelain"]).lines.map(&:strip) == ["M a.txt", "?? .github/"]

    Cleanup
    FileUtils.rm_rf(workspace)
  end

  test "the sync has one path whatever the tree's state: the triggers are asked for the minted branch, the commit's sha is pushed to it, handed to the block and the branch deleted after" do
    Given "the three roles, and a branch minted for the runner"
    triggers = typed_mock(Dev::Lifecycle::WorkflowTriggers)
    commit = typed_mock(Dev::Lifecycle::SnapshotCommit)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    branch = Dev::Lifecycle::SnapshotBranch.mint(runner: "cellbound-3d", now: Time.utc(2026, 11, 5), nonce: "a1b2c3")
    seen = nil

    When
    result = sync(triggers:, commit:, branches:).sync(runner: "cellbound-3d") do |snapshot|
      seen = snapshot
      :dispatched
    end

    Then
    1 * Dev::Lifecycle::SnapshotBranch.mint(runner: "cellbound-3d") >> branch
    1 * triggers.assert_none_fire_on_push_to!(branch.name)
    1 * commit.create >> SHA
    1 * branches.push(SHA, branch)
    1 * branches.delete([branch])
    result == :dispatched
    seen == Dev::Lifecycle::Snapshot.new(sha: SHA, branch:)
  end

  test "over a real origin, the branch is deleted when the block raises, and the error is the block's" do
    Given
    workspace = Pathname(Dir.mktmpdir("snapshot-sync-"))
    root, origin = checkout_with_origin(workspace)
    error_class = Class.new(RuntimeError)

    When
    Dev::Lifecycle::SnapshotSync.new(root:, out: StringIO.new).sync(runner: "box") { |_snapshot| raise error_class, "the run failed" }

    Then
    error = raises(error_class)
    error.message == "the run failed"
    remote_heads(origin).keys == ["refs/heads/main"]

    Cleanup
    FileUtils.rm_rf(workspace)
  end

  test "an unfiltered push trigger refuses before anything is committed or pushed" do
    Given "a checkout whose CI runs on every push"
    triggers = typed_mock(Dev::Lifecycle::WorkflowTriggers)
    commit = typed_mock(Dev::Lifecycle::SnapshotCommit)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    branch = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: Time.utc(2026, 11, 5), nonce: "a1b2c3")
    ran = false

    When
    sync(triggers:, commit:, branches:).sync(runner: "box") { |_snapshot| ran = true }

    Then
    1 * Dev::Lifecycle::SnapshotBranch.mint(runner: "box") >> branch
    1 * triggers.assert_none_fire_on_push_to!(branch.name) >>
      raises(Dev::Lifecycle::WorkflowTriggers::UnfilteredPushTriggerError, "pushing the snapshot branch #{branch.name} would run .github/workflows/ci.yml")
    0 * commit.create
    0 * branches.push
    0 * branches.delete
    raises(Dev::Lifecycle::WorkflowTriggers::UnfilteredPushTriggerError)
    !ran
  end

  test "a runner label that cannot name a branch refuses before anything is asked of the roles" do
    Given
    triggers = typed_mock(Dev::Lifecycle::WorkflowTriggers)
    commit = typed_mock(Dev::Lifecycle::SnapshotCommit)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)

    When
    sync(triggers:, commit:, branches:).sync(runner: "a/b") { |_snapshot| nil }

    Then
    0 * triggers.assert_none_fire_on_push_to!
    0 * commit.create
    0 * branches.push
    0 * branches.delete
    raises(Dev::Lifecycle::SnapshotBranch::InvalidRunnerLabelError)
  end

  test "a push the origin refuses is a PushError, the block never runs and there is no branch to delete" do
    Given "a namespace that refuses the push"
    triggers = typed_mock(Dev::Lifecycle::WorkflowTriggers)
    commit = typed_mock(Dev::Lifecycle::SnapshotCommit)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    branch = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: Time.utc(2026, 11, 5), nonce: "a1b2c3")
    ran = false

    When
    sync(triggers:, commit:, branches:).sync(runner: "box") { |_snapshot| ran = true }

    Then
    1 * Dev::Lifecycle::SnapshotBranch.mint(runner: "box") >> branch
    1 * triggers.assert_none_fire_on_push_to!(branch.name)
    1 * commit.create >> SHA
    1 * branches.push(SHA, branch) >> raises(Dev::Lifecycle::SnapshotBranches::PushError, "could not push the snapshot to origin as #{branch}: no credential")
    0 * branches.delete
    raises(Dev::Lifecycle::SnapshotBranches::PushError)
    !ran
  end

  test "a delete the origin refuses is reported with the prune as the fallback, and the block's result stands" do
    Given "a namespace that accepts the push and refuses the delete"
    triggers = typed_mock(Dev::Lifecycle::WorkflowTriggers)
    commit = typed_mock(Dev::Lifecycle::SnapshotCommit)
    branches = typed_mock(Dev::Lifecycle::SnapshotBranches)
    branch = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: Time.utc(2026, 11, 5), nonce: "a1b2c3")
    out = StringIO.new

    When
    result = sync(triggers:, commit:, branches:, out:).sync(runner: "box") { |snapshot| snapshot.branch }

    Then
    1 * Dev::Lifecycle::SnapshotBranch.mint(runner: "box") >> branch
    1 * triggers.assert_none_fire_on_push_to!(branch.name)
    1 * commit.create >> SHA
    1 * branches.push(SHA, branch)
    1 * branches.delete([branch]) >> raises(Dev::Lifecycle::SnapshotBranches::DeleteError, "could not delete #{branch} from origin: remote: deleting refs is denied")
    result == branch
    out.string == "could not delete #{branch} from origin: remote: deleting refs is denied; `dev cache gc` prunes it after 7 days\n"
  end

  private

  # The sync step over scripted roles; the root is never read, the roles answer for it.
  def sync(triggers:, commit:, branches:, out: StringIO.new)
    Dev::Lifecycle::SnapshotSync.new(root: ROOT, triggers:, commit:, branches:, out:)
  end

  def checkout_with_origin(workspace)
    origin = workspace / "origin.git"
    root = workspace / "checkout"
    Dev::Lifecycle::Git.new(root: workspace).capture(["init", "-q", "--bare", origin.to_s])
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

  def write_workflow(root, on_block)
    dir = root / ".github" / "workflows"
    dir.mkpath
    (dir / "ci.yml").write("name: CI\n#{on_block}jobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps: []\n")
  end

  def remote_heads(origin)
    Dev::Lifecycle::Git.new(root: origin).capture(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/"])
      .lines.to_h { |line| line.strip.split(" ", 2) }
  end
end

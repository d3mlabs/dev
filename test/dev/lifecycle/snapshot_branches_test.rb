# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "stringio"
require "time"
require "tmpdir"

# The snapshot namespace's logic over a scripted Git (what it asks origin,
# by argv, and what it makes of the answers and refusals), and two tests
# over a real bare origin for the verdicts that are git's own: a commit
# force-pushed to its branch and read back, and a prune that lists the
# namespace and deletes the expired.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::SnapshotBranchesTest < Minitest::Test
  include SorbetHelper

  WEEK = 7 * 24 * 60 * 60
  HEAD = "a3f1c2d4e5b6978801234567890abcdef1234567"
  PUSH = ["push", "--quiet", "--no-verify"].freeze
  LS_REMOTE = ["ls-remote", "--heads", "origin", "refs/heads/dev/build/*"].freeze

  test "over a real origin, push lands a commit on its branch at origin without moving HEAD or the local branches" do
    Given "a checkout with a bare origin and a commit reachable from no ref"
    workspace = Pathname(Dir.mktmpdir("snapshot-branches-"))
    root, origin = checkout_with_origin(workspace)
    git = Dev::Lifecycle::Git.new(root:)
    (root / "a.txt").write("changed\n")
    sha = Dev::Lifecycle::SnapshotCommit.new(git:).create
    branch = Dev::Lifecycle::SnapshotBranch.mint(runner: "cellbound-3d", now: Time.utc(2026, 11, 5), nonce: "a1b2c3")

    When
    Dev::Lifecycle::SnapshotBranches.new(git:, out: StringIO.new).push(sha, branch)

    Then
    remote_heads(origin) == { "refs/heads/main" => git.capture(["rev-parse", "HEAD"]).strip, branch.ref => sha }
    git.capture(["branch", "--list"]).strip == "* main"

    Cleanup
    FileUtils.rm_rf(workspace)
  end

  test "a push the remote refuses is a PushError with git's reason" do
    Given "an origin that refuses the push"
    git = typed_mock(Dev::Lifecycle::Git)
    branch = Dev::Lifecycle::SnapshotBranch.mint(runner: "r", nonce: "a1b2c3")

    When
    Dev::Lifecycle::SnapshotBranches.new(git:, out: StringIO.new).push(HEAD, branch)

    Then "the push is forced, hook-free and by sha, and the refusal carries git's words"
    1 * git.capture([*PUSH, "--force", "origin", "#{HEAD}:#{branch.ref}"]) >>
      raises(Dev::Lifecycle::Git::CommandFailedError, "git push failed in /checkout: fatal: 'origin' does not appear to be a git repository")
    error = raises(Dev::Lifecycle::SnapshotBranches::PushError)
    error.message == "could not push the snapshot to origin as #{branch}: git push failed in /checkout: fatal: 'origin' does not appear to be a git repository"
  end

  test "list reads every snapshot branch on origin and leaves a hand-made name under the namespace out" do
    Given "an origin listing two snapshot branches and a stray dev/build/foo"
    git = typed_mock(Dev::Lifecycle::Git)
    older = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: Time.utc(2026, 10, 1), nonce: "000001")
    newer = Dev::Lifecycle::SnapshotBranch.mint(runner: "hosted", now: Time.utc(2026, 11, 5), nonce: "000002")

    When
    listed = Dev::Lifecycle::SnapshotBranches.new(git:, out: StringIO.new).list

    Then
    1 * git.capture(LS_REMOTE) >> ls_remote_listing(older.ref, "refs/heads/dev/build/foo", newer.ref)
    listed == [older, newer]
  end

  test "list over an origin it cannot reach is a ListError naming the namespace" do
    Given "an origin git cannot reach"
    git = typed_mock(Dev::Lifecycle::Git)

    When
    Dev::Lifecycle::SnapshotBranches.new(git:, out: StringIO.new).list

    Then
    1 * git.capture(LS_REMOTE) >> raises(Dev::Lifecycle::Git::CommandFailedError, "git ls-remote failed in /checkout: fatal: could not read from remote")
    error = raises(Dev::Lifecycle::SnapshotBranches::ListError)
    error.message == "could not list dev/build/* on origin: git ls-remote failed in /checkout: fatal: could not read from remote"
  end

  test "delete the origin refuses is a DeleteError naming the branches" do
    Given "an origin that refuses deletes, and two snapshot branches"
    git = typed_mock(Dev::Lifecycle::Git)
    first = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", nonce: "000001")
    second = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", nonce: "000002")

    When
    Dev::Lifecycle::SnapshotBranches.new(git:, out: StringIO.new).delete([first, second])

    Then "one round trip deletes both; the refusal names both"
    1 * git.capture([*PUSH, "origin", "--delete", first.ref, second.ref]) >>
      raises(Dev::Lifecycle::Git::CommandFailedError, "git push failed in /checkout: remote: deleting refs is denied")
    error = raises(Dev::Lifecycle::SnapshotBranches::DeleteError)
    error.message == "could not delete #{first}, #{second} from origin: git push failed in /checkout: remote: deleting refs is denied"
  end

  test "over a real origin, prune deletes the branches older than the retention, reports each and keeps the rest" do
    Given "an origin with an expired, a fresh and a boundary snapshot branch"
    workspace = Pathname(Dir.mktmpdir("snapshot-branches-"))
    root, origin = checkout_with_origin(workspace)
    git = Dev::Lifecycle::Git.new(root:)
    head = git.capture(["rev-parse", "HEAD"]).strip
    now = Time.utc(2026, 11, 12, 12, 0, 0)
    expired = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: now - WEEK - 1, nonce: "000001")
    boundary = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: now - WEEK, nonce: "000002")
    fresh = Dev::Lifecycle::SnapshotBranch.mint(runner: "hosted", now: now - 60, nonce: "000003")
    git.capture(["push", "-q", "origin", *[expired, boundary, fresh].map { |branch| "#{head}:#{branch.ref}" }])
    out = StringIO.new

    When
    deleted = Dev::Lifecycle::SnapshotBranches.new(git:, out:).prune(now:)

    Then
    deleted == [expired]
    remote_heads(origin).keys.sort == ["refs/heads/main", boundary.ref, fresh.ref].sort
    out.string == ">>> gc: removed snapshot branch #{expired} from origin\n"

    Cleanup
    FileUtils.rm_rf(workspace)
  end

  test "prune with nothing expired deletes nothing and says nothing" do
    Given "an origin listing one fresh snapshot branch"
    git = typed_mock(Dev::Lifecycle::Git)
    now = Time.utc(2026, 11, 12, 12, 0, 0)
    fresh = Dev::Lifecycle::SnapshotBranch.mint(runner: "hosted", now: now - 60, nonce: "000003")
    out = StringIO.new

    When
    deleted = Dev::Lifecycle::SnapshotBranches.new(git:, out:).prune(now:)

    Then
    1 * git.capture(LS_REMOTE) >> ls_remote_listing(fresh.ref)
    0 * git.capture(includes("push"))
    deleted == []
    out.string == ""
  end

  test "prune over an origin it cannot list is reported and skipped, never a failure" do
    Given "an origin git cannot reach"
    git = typed_mock(Dev::Lifecycle::Git)
    out = StringIO.new

    When
    deleted = Dev::Lifecycle::SnapshotBranches.new(git:, out:).prune

    Then
    1 * git.capture(LS_REMOTE) >> raises(Dev::Lifecycle::Git::CommandFailedError, "git ls-remote failed in /checkout: fatal: could not read from remote")
    deleted == []
    out.string == ">>> gc: skipping snapshot branches — could not list dev/build/* on origin: git ls-remote failed in /checkout: fatal: could not read from remote\n"
  end

  test "prune over an origin it cannot write is reported and skipped" do
    Given "an origin listing an expired branch, that refuses deletes"
    git = typed_mock(Dev::Lifecycle::Git)
    now = Time.utc(2026, 11, 12, 12, 0, 0)
    expired = Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: Time.utc(2020, 1, 1), nonce: "000001")
    out = StringIO.new

    When
    deleted = Dev::Lifecycle::SnapshotBranches.new(git:, out:).prune(now:)

    Then
    1 * git.capture(LS_REMOTE) >> ls_remote_listing(expired.ref)
    1 * git.capture([*PUSH, "origin", "--delete", expired.ref]) >>
      raises(Dev::Lifecycle::Git::CommandFailedError, "git push failed in /checkout: remote: deleting refs is denied")
    deleted == []
    out.string.start_with?(">>> gc: skipping snapshot branches — could not delete #{expired} from origin")
  end

  test "delete with no branches asks the remote nothing" do
    Given "an origin that would refuse anything asked of it"
    git = typed_mock(Dev::Lifecycle::Git)

    When
    Dev::Lifecycle::SnapshotBranches.new(git:, out: StringIO.new).delete([])

    Then "no round trip, so no DeleteError"
    0 * git.capture(includes("push"))
  end

  test "the retention is seven days" do
    Expect
    Dev::Lifecycle::SnapshotBranches::MAX_AGE_DAYS == 7
    Dev::Lifecycle::SnapshotBranches::MAX_AGE == WEEK
  end

  private

  # A checkout with one commit on `main`, pushed to a bare `origin` beside it.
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

  def remote_heads(origin)
    Dev::Lifecycle::Git.new(root: origin).capture(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/"])
      .lines.to_h { |line| line.strip.split(" ", 2) }
  end

  # `git ls-remote --heads` as git prints it: one `<sha>\t<ref>` line per
  # branch, every branch here at the same commit.
  def ls_remote_listing(*refs)
    refs.map { |ref| "#{HEAD}\t#{ref}\n" }.join
  end
end

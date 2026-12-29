# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# The snapshot commit's logic over a scripted Git (what it asks git, by
# argv, and what it makes of the answers), and two tests over a real
# checkout for the verdicts that are git's own: the commit a dirty tree
# snapshots to, and the tracked file `.gitignore` also names.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::SnapshotCommitTest < Minitest::Test
  include SorbetHelper

  HEAD = "a3f1c2d4e5b6978801234567890abcdef1234567"
  TREE = "0f0e0d0c0b0a09080706050403020100ffeeddcc"
  SNAPSHOT = "5e5d5c5b5a59585756555453525150494847464f"
  # What the snapshot's temporary index reaches git as: the one variable
  # every read and write of the index carries.
  INDEX_ENV = "GIT_INDEX_FILE"

  test "over a real checkout, a dirty tree snapshots to a new commit on HEAD carrying the modified, new and deleted files" do
    Given "a committed repo with a modified file, a new file, a deleted file and an ignored one"
    root = repo_with_commit
    git = Dev::Lifecycle::Git.new(root:)
    head = git.capture(["rev-parse", "HEAD"]).strip
    (root / "a.txt").write("changed\n")
    (root / "new.txt").write("new\n")
    (root / "gone.txt").delete
    (root / ".gitignore").write("*.log\n")
    (root / "noise.log").write("ignored\n")

    When
    sha = Dev::Lifecycle::SnapshotCommit.new(git:).create

    Then "the snapshot is a child of HEAD with the working tree's content; HEAD, the branch and the operator's index are untouched"
    sha != head
    git.capture(["rev-parse", "#{sha}^"]).strip == head
    git.capture(["show", "#{sha}:a.txt"]) == "changed\n"
    git.capture(["show", "#{sha}:new.txt"]) == "new\n"
    git.capture(["show", "#{sha}:.gitignore"]) == "*.log\n"
    git.capture(["ls-tree", "--name-only", sha]).lines.map(&:strip).sort == [".gitignore", "a.txt", "new.txt"]
    git.capture(["log", "-1", "--format=%s %an", sha]).strip == "dev snapshot of the working tree at #{head[0, 12]} dev"
    git.capture(["rev-parse", "HEAD"]).strip == head
    git.capture(["status", "--porcelain"]).lines.map(&:strip).sort == ["?? .gitignore", "?? new.txt", "D gone.txt", "M a.txt"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a clean tree snapshots to HEAD itself: the tree written from the temporary index is HEAD's, so no commit is made" do
    Given "a checkout whose HEAD's tree is what the index writes"
    git = typed_mock(Dev::Lifecycle::Git)

    When
    sha = Dev::Lifecycle::SnapshotCommit.new(git:).create

    Then "the index is seeded from HEAD, the tree added and written, and compared to HEAD's"
    1 * git.succeeds?(["rev-parse", "--git-dir"]) >> true
    1 * git.succeeds?(["rev-parse", "--verify", "--quiet", "HEAD"]) >> true
    1 * git.capture(["rev-parse", "HEAD"]) >> "#{HEAD}\n"
    1 * git.capture(["read-tree", HEAD], env: has_key(INDEX_ENV)) >> ""
    1 * git.capture(["add", "--all"], env: has_key(INDEX_ENV)) >> ""
    1 * git.capture(["write-tree"], env: has_key(INDEX_ENV)) >> "#{TREE}\n"
    1 * git.capture(["rev-parse", "#{HEAD}^{tree}"]) >> "#{TREE}\n"
    0 * git.capture(includes("commit-tree"), env: anything)
    sha == HEAD
  end

  test "over a real checkout, a tracked file that .gitignore also names stays in the snapshot" do
    Given "a repo tracking a file its .gitignore matches"
    root = repo_with_commit
    git = Dev::Lifecycle::Git.new(root:)
    (root / ".gitignore").write("a.txt\n")
    git.capture(["add", ".gitignore"])
    git.capture(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "ignore a"])
    (root / "a.txt").write("still tracked\n")

    When
    sha = Dev::Lifecycle::SnapshotCommit.new(git:).create

    Then
    git.capture(["show", "#{sha}:a.txt"]) == "still tracked\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a repository with no commit yet snapshots to a parentless commit: no HEAD to seed the index from or to parent, and dev's own identity" do
    Given "a checkout git answers has no HEAD"
    git = typed_mock(Dev::Lifecycle::Git)

    When
    sha = Dev::Lifecycle::SnapshotCommit.new(git:).create

    Then
    1 * git.succeeds?(["rev-parse", "--git-dir"]) >> true
    1 * git.succeeds?(["rev-parse", "--verify", "--quiet", "HEAD"]) >> false
    0 * git.capture(includes("read-tree"), env: anything)
    1 * git.capture(["add", "--all"], env: has_key(INDEX_ENV)) >> ""
    1 * git.capture(["write-tree"], env: has_key(INDEX_ENV)) >> "#{TREE}\n"
    1 * git.capture(["commit-tree", TREE, "-m", "dev snapshot of the working tree"], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV) >> "#{SNAPSHOT}\n"
    sha == SNAPSHOT
  end

  test "a dirty tree's commit parents HEAD and names it in the message, under dev's own identity" do
    Given "a checkout whose index writes a tree other than HEAD's"
    git = typed_mock(Dev::Lifecycle::Git)

    When
    sha = Dev::Lifecycle::SnapshotCommit.new(git:).create

    Then
    1 * git.succeeds?(["rev-parse", "--git-dir"]) >> true
    1 * git.succeeds?(["rev-parse", "--verify", "--quiet", "HEAD"]) >> true
    1 * git.capture(["rev-parse", "HEAD"]) >> "#{HEAD}\n"
    1 * git.capture(["read-tree", HEAD], env: has_key(INDEX_ENV)) >> ""
    1 * git.capture(["add", "--all"], env: has_key(INDEX_ENV)) >> ""
    1 * git.capture(["write-tree"], env: has_key(INDEX_ENV)) >> "#{TREE}\n"
    1 * git.capture(["rev-parse", "#{HEAD}^{tree}"]) >> "1111111111111111111111111111111111111111\n"
    1 * git.capture(["commit-tree", TREE, "-p", HEAD, "-m", "dev snapshot of the working tree at #{HEAD[0, 12]}"], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV) >>
      "#{SNAPSHOT}\n"
    sha == SNAPSHOT
  end

  test "outside a checkout there is nothing to snapshot: the refusal names the root, and nothing else is asked of git" do
    Given "a root git says is no checkout"
    root = Pathname("/nowhere/project")
    git = typed_mock(Dev::Lifecycle::Git)

    When
    Dev::Lifecycle::SnapshotCommit.new(git:).create

    Then
    1 * git.succeeds?(["rev-parse", "--git-dir"]) >> false
    _ * git.root >> root
    0 * git.capture(anything, env: anything)
    error = raises(Dev::Lifecycle::SnapshotCommit::NotACheckoutError)
    error.message.include?("/nowhere/project")
  end

  private

  def repo_with_commit
    root = Pathname(Dir.mktmpdir("snapshot-commit-"))
    git = Dev::Lifecycle::Git.new(root:)
    git.capture(["init", "-q"])
    (root / "a.txt").write("a\n")
    (root / "gone.txt").write("gone\n")
    git.capture(["add", "a.txt", "gone.txt"])
    git.capture(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one"])
    root
  end
end

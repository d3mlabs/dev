# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"

# Dev::Plan::Rebase against real repositories: a bare origin whose `main`
# moves under a branch, and a clone on the branch. What git does — stop
# on a conflict, refuse a `--continue` on an empty resolution, mark a
# base-held patch in `cherry` — is what the class is about, so nothing
# here is mocked.
transform!(RSpock::AST::Transformation)
class Dev::Plan::RebaseTest < Minitest::Test
  IDENTITY = ["-c", "user.name=t", "-c", "user.email=t@t"].freeze
  BRANCH = "ai/5-thing"
  THREE_LINES = "one\ntwo\nthree\n"

  def setup
    super
    @dir = Pathname(Dir.mktmpdir("rebase-"))
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  test "a branch of one commit whose base moved elsewhere applies cleanly: the one commit sits on the base's new head, its author kept and dev the committer, nothing squashed, no conflicts, not in progress" do
    Given "the branch one commit ahead, main moved in another file"
    origin, clone = fixture
    commit(clone, "thing.txt", "thing\n", "add thing")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "other.txt", "other\n")

    When
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    Then
    !rebase.in_progress?
    rebase.conflicts == []
    rebase.squashed == 0
    rebase.head_before == head_before
    rebase.base_head == git(origin, "rev-parse", "main")
    rebase.fork_point == git(origin, "rev-parse", "main~1")
    git(clone, "rev-parse", "HEAD~1") == rebase.base_head
    git(clone, "log", "-1", "--format=%an|%cn|%s") == "t|dev|add thing"
    (clone / "thing.txt").exist? && (clone / "other.txt").exist?
    git(clone, "status", "--porcelain") == ""
  end

  test "a branch of several commits is squashed to one before the replay: the first commit's message, the folded commits' co-author trailers joined to it, dev the author" do
    Given
    origin, clone = fixture
    commit(clone, "a.txt", "a\n", "first thing\n\nCo-authored-by: Ann <ann@example.com>")
    commit(clone, "b.txt", "b\n", "second thing\n\nCo-authored-by: Bob <bob@example.com>")
    commit(clone, "c.txt", "c\n", "third thing\n\nCo-authored-by: Ann <ann@example.com>")
    advance_main(origin, "other.txt", "other\n")

    When
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    Then
    rebase.squashed == 3
    !rebase.in_progress?
    git(clone, "rev-list", "--count", "origin/main..HEAD") == "1"
    git(clone, "log", "-1", "--format=%B").strip == "first thing\n\nCo-authored-by: Ann <ann@example.com>\nCo-authored-by: Bob <bob@example.com>"
    git(clone, "log", "-1", "--format=%an") == "dev"
    %w[a.txt b.txt c.txt other.txt].all? { |file| (clone / file).exist? }
  end

  test "a squash of messages without trailers keeps the first message alone, the folded ones starting a trailer block only when they carry one" do
    Given
    origin, clone = fixture
    commit(clone, "a.txt", "a\n", "first thing")
    commit(clone, "b.txt", "b\n", "fix: second thing\n\nCo-authored-by: Bob <bob@example.com>")
    advance_main(origin, "other.txt", "other\n")

    When
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    Then
    rebase.squashed == 2
    git(clone, "log", "-1", "--format=%B").strip == "first thing\n\nCo-authored-by: Bob <bob@example.com>"
  end

  test "a branch and its base editing the same lines stops the rebase with the unmerged path, in progress; resolved and staged, continue! finishes it on the base's head" do
    Given "both sides rewrite shared.txt"
    origin, clone = fixture
    commit(clone, "shared.txt", "one\nbranch\nthree\n", "branch side")
    advance_main(origin, "shared.txt", "one\nbase\nthree\n")
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")

    When
    rebase.start!
    stopped = rebase.in_progress?
    markers = (clone / "shared.txt").read.include?("<<<<<<<")
    (clone / "shared.txt").write("one\nbase then branch\nthree\n")
    git(clone, "add", "shared.txt")
    rebase.continue!

    Then
    stopped
    markers
    rebase.conflicts == ["shared.txt"]
    !rebase.in_progress?
    git(clone, "rev-parse", "HEAD~1") == git(origin, "rev-parse", "main")
    git(clone, "log", "-1", "--format=%s") == "branch side"
    (clone / "shared.txt").read == "one\nbase then branch\nthree\n"
    git(clone, "status", "--porcelain") == ""
    !(clone / ".git/rebase-merge").exist?
  end

  # dev's `.gitattributes` marks docs/DECISIONS.md `merge=union` (dev#1378):
  # the one file every node appends to, where two writers after the same
  # line would otherwise stop each rebase. The attribute is the tree's,
  # read by the rebase's merge as it is by any other.
  test "two branches that each appended a paragraph after the same line of a `merge=union` file rebase cleanly with both paragraphs — the rebase honours the tree's .gitattributes" do
    Given "a decisions log, the branch and main each appending a note after its first entry"
    decisions = "# Decisions\n\n**Note 1.** One.\n\n**Note 2.** Two.\n"
    origin, clone = fixture(files: { ".gitattributes" => "docs/DECISIONS.md merge=union\n", "docs/DECISIONS.md" => decisions })
    commit(clone, "docs/DECISIONS.md", decisions.sub("\n**Note 2.**", "\n**Note B.** Branch.\n\n**Note 2.**"), "branch: note B")
    advance_main(origin, "docs/DECISIONS.md", decisions.sub("\n**Note 2.**", "\n**Note A.** Main.\n\n**Note 2.**"))

    When
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    Then "applied with both notes — union joins the two hunks, folding the blank line they shared"
    !rebase.in_progress?
    rebase.conflicts == []
    git(clone, "rev-parse", "HEAD~1") == git(origin, "rev-parse", "main")
    (clone / "docs/DECISIONS.md").read == "# Decisions\n\n**Note 1.** One.\n\n**Note A.** Main.\n**Note B.** Branch.\n\n**Note 2.** Two.\n"
    git(clone, "status", "--porcelain") == ""
  end

  test "abort! on a stopped rebase leaves the branch as it was, the squash before it undone: every commit back under its sha, the tree clean" do
    Given "two commits on the branch, one of them conflicting with main"
    origin, clone = fixture
    commit(clone, "a.txt", "a\n", "first")
    commit(clone, "shared.txt", "one\nbranch\nthree\n", "second")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "shared.txt", "one\nbase\nthree\n")
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")

    When
    rebase.start!
    squashed_while_stopped = rebase.squashed
    rebase.abort!

    Then
    squashed_while_stopped == 2
    rebase.squashed == 0
    !rebase.in_progress?
    git(clone, "rev-parse", "HEAD") == head_before
    git(clone, "log", "--format=%s", "origin/main~1..HEAD").lines.map(&:strip) == %w[second first]
    git(clone, "status", "--porcelain") == ""
    (clone / "shared.txt").read == "one\nbranch\nthree\n"
  end

  test "continue! with a marker still in the tree is UnresolvedError naming the path, the rebase aborted and the branch as it was" do
    Given
    origin, clone = fixture
    commit(clone, "shared.txt", "one\nbranch\nthree\n", "branch side")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "shared.txt", "one\nbase\nthree\n")
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    When
    rebase.continue!

    Then
    error = raises(Dev::Plan::Rebase::UnresolvedError)
    error.message == "the rebase onto main was left unresolved (shared.txt) — aborted; the branch is as it was"
    !rebase.in_progress?
    git(clone, "rev-parse", "HEAD") == head_before
    (clone / "shared.txt").read == "one\nbranch\nthree\n"
    git(clone, "status", "--porcelain") == ""
  end

  test "a --continue git refuses — the markers resolved and staged, another tracked file left unstaged beside them — is ContinueFailedError carrying its words, the rebase aborted and the branch as it was" do
    Given
    origin, clone = fixture
    commit(clone, "shared.txt", "one\nbranch\nthree\n", "branch side")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "shared.txt", "one\nbase\nthree\n")
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    When
    (clone / "shared.txt").write("one\nbase then branch\nthree\n")
    git(clone, "add", "shared.txt")
    (clone / "README.md").write("unstaged\n")
    rebase.continue!

    Then
    error = raises(Dev::Plan::Rebase::ContinueFailedError)
    error.message.start_with?("git rebase --continue failed in #{clone}")
    error.message.end_with?(" — aborted; the branch is as it was")
    !rebase.in_progress?
    git(clone, "rev-parse", "HEAD") == head_before
    (clone / "shared.txt").read == "one\nbranch\nthree\n"
  end

  test "a rebase that cannot start — an uncommitted change in the tree — is FailedError carrying git's words, nothing moved, the change still there" do
    Given
    origin, clone = fixture
    commit(clone, "thing.txt", "thing\n", "add thing")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "other.txt", "other\n")
    (clone / "thing.txt").write("edited\n")

    When
    Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main").start!

    Then
    error = raises(Dev::Plan::Rebase::FailedError)
    error.message.include?("unstaged changes")
    error.message.end_with?(" — aborted; the branch is as it was")
    git(clone, "rev-parse", "HEAD") == head_before
    (clone / "thing.txt").read == "edited\n"
  end

  test "a branch of several commits that cannot start still undoes its squash: the commits are back under their shas" do
    Given "two commits and a dirty tree"
    origin, clone = fixture
    commit(clone, "a.txt", "a\n", "first")
    commit(clone, "b.txt", "b\n", "second")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "other.txt", "other\n")
    (clone / "a.txt").write("edited\n")
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")

    When
    rebase.start!

    Then
    raises Dev::Plan::Rebase::FailedError
    rebase.squashed == 0
    git(clone, "rev-parse", "HEAD") == head_before
    git(clone, "log", "--format=%s", "origin/main~1..HEAD").lines.map(&:strip) == %w[second first]
  end

  test "a squash whose commit git refuses — a pre-commit hook in the clone — is FailedError carrying the hook's words, the head back on the branch's commits, nothing replayed" do
    Given "two commits, and a hook that refuses every commit"
    origin, clone = fixture
    commit(clone, "a.txt", "a\n", "first")
    commit(clone, "b.txt", "b\n", "second")
    head_before = git(clone, "rev-parse", "HEAD")
    advance_main(origin, "other.txt", "other\n")
    hook = clone / ".git" / "hooks" / "pre-commit"
    hook.dirname.mkpath
    hook.write("#!/bin/sh\necho 'the hook refuses' >&2\nexit 1\n")
    hook.chmod(0o755)
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")

    When
    rebase.start!

    Then
    error = raises(Dev::Plan::Rebase::FailedError)
    error.message.start_with?("git commit -q -m")
    error.message.include?("the hook refuses")
    error.message.end_with?(" — the branch is as it was")
    rebase.squashed == 0
    !rebase.in_progress?
    git(clone, "rev-parse", "HEAD") == head_before
    git(clone, "status", "--porcelain") == ""
    !(clone / "other.txt").exist?
  end

  test "a stacked branch whose dependency merged rewritten forks above the dependency's commits: `git cherry` lifts the fork point over the patches the base holds under other shas, so the squash and the replay take the branch's own commits alone" do
    Given "a dependency branch of two commits; the node's branch cut on it with two commits of its own; the dependency rebased onto main and merged — its patches under new shas"
    origin, clone = fixture
    commit(clone, "dep-a.txt", "a\n", "dep: a")
    commit(clone, "dep-b.txt", "b\n", "dep: b")
    dependency_head = git(clone, "rev-parse", "HEAD")
    commit(clone, "thing.txt", "thing\n", "the node's thing")
    commit(clone, "more.txt", "more\n", "more of it")
    rebase_merge_onto_main(origin, dependency_head)

    When
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    Then "the fork point is the dependency's head — lifted: the merge-base is beneath it, main holding the patches under other shas; the two own commits squashed — the dependency's message never taken — and replayed without a conflict"
    git(clone, "merge-base", "origin/main", dependency_head) != dependency_head
    rebase.fork_point == dependency_head
    rebase.squashed == 2
    !rebase.in_progress?
    git(clone, "rev-list", "--count", "origin/main..HEAD") == "1"
    git(clone, "log", "-1", "--format=%s") == "the node's thing"
    git(clone, "log", "--format=%s", "origin/main").lines.map(&:strip) == ["dep: b", "dep: a", "one"]
    %w[dep-a.txt dep-b.txt thing.txt more.txt].all? { |file| (clone / file).exist? }
  end

  test "start! twice on one object is AlreadyStartedError: one object is one rebase" do
    Given
    origin, clone = fixture
    commit(clone, "thing.txt", "thing\n", "add thing")
    advance_main(origin, "other.txt", "other\n")
    rebase = Dev::Plan::Rebase.new(git: Dev::Lifecycle::Git.new(root: clone), base: "main")
    rebase.start!

    When
    rebase.start!

    Then
    raises Dev::Plan::Rebase::AlreadyStartedError
  end

  private

  # A bare origin with `main` (README.md, shared.txt of three lines) and a
  # clone of it on the node's branch, one commit behind nothing yet.
  #
  # @return [Array(Pathname, Pathname)] the origin, the clone
  def fixture(files: {})
    seed = @dir / "seed"
    seed.mkpath
    git(seed, "init", "-q", "-b", "main")
    (seed / "README.md").write("readme\n")
    (seed / "shared.txt").write(THREE_LINES)
    files.each do |path, content|
      (seed / path).dirname.mkpath
      (seed / path).write(content)
    end
    git(seed, *IDENTITY, "add", "-A")
    git(seed, *IDENTITY, "commit", "-q", "-m", "one")
    origin = @dir / "origin.git"
    system("git", "init", "-q", "--bare", "-b", "main", origin.to_s, exception: true)
    git(seed, "push", "-q", origin.to_s, "main")
    clone = @dir / "clone"
    system("git", "clone", "-q", origin.to_s, clone.to_s, exception: true)
    git(clone, "checkout", "-q", "-b", BRANCH)
    [origin, clone]
  end

  # One commit in `dir` writing `file`, as the test identity.
  def commit(dir, file, content, message)
    (dir / file).write(content)
    git(dir, *IDENTITY, "add", file)
    git(dir, *IDENTITY, "commit", "-q", "-m", message)
  end

  # Move origin's main by one commit writing `file`, through a clone of its own.
  def advance_main(origin, file, content)
    in_clone_of(origin) do |work|
      commit(work, file, content, "main: #{file}")
      git(work, "push", "-q", "origin", "main")
    end
  end

  # Replay the commits from origin's main up to `head` onto main one by
  # one, as GitHub's "rebase and merge" does: the same patches under
  # other shas. The forge's own committer identity makes the shas differ
  # for certain — under the author's, a pick within the same second as
  # the original reproduces its sha.
  def rebase_merge_onto_main(origin, head)
    in_clone_of(origin) do |work|
      git(work, "fetch", "-q", (@dir / "clone").to_s, head)
      commits = git(work, "rev-list", "--reverse", "origin/main..#{head}").lines.map(&:strip)
      git(work, "-c", "user.name=forge", "-c", "user.email=noreply@forge", "cherry-pick", *commits)
      git(work, "push", "-q", "origin", "main")
    end
  end

  def in_clone_of(origin)
    work = Pathname(Dir.mktmpdir("work-", @dir))
    system("git", "clone", "-q", origin.to_s, work.to_s, exception: true)
    yield work
  ensure
    FileUtils.rm_rf(work)
  end

  def git(root, *args)
    Dev::Lifecycle::Git.new(root: root).capture(args).strip
  end
end

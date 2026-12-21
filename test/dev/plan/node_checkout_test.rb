# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"

# Dev::Plan::NodeCheckout against real repositories: a bare origin with a
# default branch and dependency branches, and a clone the pass works in.
transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeCheckoutTest < Minitest::Test
  IDENTITY = ["-c", "user.name=t", "-c", "user.email=t@t"].freeze

  test "prepare with no bases stands the clone on origin's default branch as the node's branch; the base read back is that branch and its sha" do
    Given
    dir, origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))

    When
    base = checkout.prepare(branch: "ai/5-thing", bases: [], default_branch: "main")

    Then
    base.branch == "main"
    base.sha == git(origin, "rev-parse", "main")
    base.stacked == []
    base.gone == []
    git(clone, "rev-parse", "--abbrev-ref", "HEAD") == "ai/5-thing"
    git(clone, "rev-parse", "HEAD") == base.sha

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "prepare stacks on the bases: detached on the first, the rest merged in; the PR's base is the last one; a base gone from origin is reported and skipped" do
    Given "origin carries two dependency branches, each one file ahead of main"
    dir, origin, clone = fixture
    branch_with_file(origin, "ai/1-a", "a.txt")
    branch_with_file(origin, "ai/2-b", "b.txt")
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))

    When
    base = checkout.prepare(branch: "ai/5-thing", bases: ["ai/1-a", "ai/9-merged-and-deleted", "ai/2-b"], default_branch: "main")

    Then "the clone has both files, on the node's branch, the merge authored as dev"
    (clone / "a.txt").exist?
    (clone / "b.txt").exist?
    git(clone, "rev-parse", "--abbrev-ref", "HEAD") == "ai/5-thing"
    base.branch == "ai/2-b"
    base.stacked == ["ai/1-a", "ai/2-b"]
    base.gone == ["ai/9-merged-and-deleted"]
    base.sha == git(clone, "rev-parse", "HEAD")
    git(clone, "log", "-1", "--format=%an").strip == "dev"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stage_changes sweeps additions, edits and deletions but never a nested checkout's gitlink; commit is authored as dev; push lands the branch on origin" do
    Given "a prepared clone the agent left changes in, one of them a nested checkout"
    dir, origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    checkout.prepare(branch: "ai/5-thing", bases: [], default_branch: "main")
    (clone / "README.md").write("edited\n")
    (clone / "new.txt").write("new\n")
    (clone / "gone.txt").delete
    nested = clone / ".ai-flow"
    nested.mkpath
    git(nested, "init", "-q")
    (nested / "x").write("x\n")
    git(nested, *IDENTITY, "add", "x")
    git(nested, *IDENTITY, "commit", "-q", "-m", "nested")

    When
    staged = checkout.stage_changes
    sha = checkout.commit("dev plan build-node: Thing\n\nRequested by @me")
    checkout.push("ai/5-thing")

    Then
    staged
    git(clone, "show", "--name-only", "--format=", "HEAD").lines.map(&:strip) == %w[README.md gone.txt new.txt]
    !git(clone, "ls-tree", "HEAD").include?(".ai-flow")
    git(clone, "log", "-1", "--format=%an <%ae>|%s").strip == "dev <dev@d3mlabs>|dev plan build-node: Thing"
    git(origin, "rev-parse", "ai/5-thing") == sha

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stage_changes on an untouched tree stages nothing" do
    Given
    dir, _origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    checkout.prepare(branch: "ai/5-thing", bases: [], default_branch: "main")

    Expect
    !checkout.stage_changes

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a second pass on the branch replaces the previous head on origin, and push never prompts" do
    Given "origin already carries a previous pass's branch"
    dir, origin, clone = fixture
    branch_with_file(origin, "ai/5-thing", "old.txt")
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    checkout.prepare(branch: "ai/5-thing", bases: [], default_branch: "main")
    (clone / "fresh.txt").write("fresh\n")
    checkout.stage_changes
    sha = checkout.commit("second pass")

    When
    checkout.push("ai/5-thing")

    Then
    git(origin, "rev-parse", "ai/5-thing") == sha
    !git(origin, "ls-tree", "--name-only", "ai/5-thing").include?("old.txt")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "ensure_clean! passes a clean tree and refuses one with #{label}, naming the path" do
    Given
    dir, _origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    checkout.ensure_clean!
    (clone / path).write("x\n")

    When
    checkout.ensure_clean!

    Then
    error = raises(Dev::Plan::NodeCheckout::DirtyTreeError)
    error.message.include?(path)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                | path
    "an untracked file"  | "stray.txt"
    "a modified file"    | "README.md"
  end

  test "current_ref is the operator's branch; restore returns there when the tree is clean and leaves a dirty tree where it is" do
    Given
    dir, _origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    git(clone, "checkout", "-q", "-b", "work")
    before = checkout.current_ref
    checkout.prepare(branch: "ai/5-thing", bases: [], default_branch: "main")
    (clone / "stray.txt").write("x\n")

    When
    left_dirty = checkout.restore(before)
    (clone / "stray.txt").delete
    restored = checkout.restore(before)

    Then
    before == "work"
    !left_dirty
    restored
    checkout.current_ref == "work"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "current_ref on a detached HEAD is the commit" do
    Given
    dir, _origin, clone = fixture
    git(clone, "checkout", "-q", "--detach")

    Expect
    Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone)).current_ref == git(clone, "rev-parse", "HEAD")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "with_lock holds the checkout's lock for the block and a second holder is busy, not waiting" do
    Given
    dir, _origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    other = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    inner = nil

    When
    value = checkout.with_lock do
      inner = assert_raises(Dev::Plan::NodeCheckout::BusyError) { other.with_lock { :never } }
      :done
    end

    Then
    value == :done
    inner.message.include?(clone.to_s)
    other.with_lock { :free } == :free
    (clone / ".git" / Dev::Plan::NodeCheckout::LOCK_FILE).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "origin_url is the remote's URL, and a checkout without one is the typed refusal" do
    Given
    dir, origin, clone = fixture
    lone = Pathname(Dir.mktmpdir("lone-"))
    git(lone, "init", "-q")

    Expect
    Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone)).origin_url == origin.to_s
    assert_raises(Dev::Plan::NodeCheckout::NoOriginError) { Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: lone)).origin_url }
      .message.include?("no origin remote")

    Cleanup
    FileUtils.rm_rf(dir)
    FileUtils.rm_rf(lone)
  end

  private

  # A bare origin with `main` (README.md, gone.txt) and a clone of it.
  #
  # @return [Array(Pathname, Pathname, Pathname)] the temp dir, the origin, the clone
  def fixture
    dir = Pathname(Dir.mktmpdir("node-checkout-"))
    seed = dir / "seed"
    seed.mkpath
    git(seed, "init", "-q", "-b", "main")
    (seed / "README.md").write("readme\n")
    (seed / "gone.txt").write("gone\n")
    git(seed, *IDENTITY, "add", "-A")
    git(seed, *IDENTITY, "commit", "-q", "-m", "one")
    origin = dir / "origin.git"
    system("git", "init", "-q", "--bare", "-b", "main", origin.to_s, exception: true)
    git(seed, "push", "-q", origin.to_s, "main")
    clone = dir / "clone"
    system("git", "clone", "-q", origin.to_s, clone.to_s, exception: true)
    [dir, origin, clone]
  end

  # Add a branch to origin, one commit ahead of main adding `file`.
  def branch_with_file(origin, branch, file)
    work = Pathname(Dir.mktmpdir("branch-"))
    system("git", "clone", "-q", origin.to_s, work.to_s, exception: true)
    git(work, "checkout", "-q", "-b", branch)
    (work / file).write("#{file}\n")
    git(work, *IDENTITY, "add", file)
    git(work, *IDENTITY, "commit", "-q", "-m", file)
    git(work, "push", "-q", "origin", branch)
  ensure
    FileUtils.rm_rf(work)
  end

  def git(root, *args)
    Dev::Lifecycle::Git.new(root: root).capture(args).strip
  end
end

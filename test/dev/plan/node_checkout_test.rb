# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"

# Dev::Plan::NodeCheckout and the Dev::Plan::NodeWorktree it adds, against
# real repositories: a bare origin with a default branch and dependency
# branches, a clone read for its common dir and remote, and the worktree
# under that common dir the pass works in.
transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeCheckoutTest < Minitest::Test
  IDENTITY = ["-c", "user.name=t", "-c", "user.email=t@t"].freeze

  test "worktree_path is <common dir>/dev/worktrees/<n>, whether or not it exists" do
    Given
    dir, _origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))

    Expect
    checkout.common_dir == clone / ".git"
    checkout.worktree_path(5) == clone / ".git" / "dev" / "worktrees" / "5"
    !checkout.worktree_path(5).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "prepare with no bases adds the worktree on origin's default branch as the node's branch, the clone untouched; the base read back is that branch and its sha" do
    Given
    dir, origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))

    When
    worktree = checkout.prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")

    Then "the worktree is under the common dir, on the node's branch, at origin's main"
    worktree.path == clone / ".git" / "dev" / "worktrees" / "5"
    worktree.branch == "ai/5-thing"
    worktree.base.branch == "main"
    worktree.base.sha == git(origin, "rev-parse", "main")
    worktree.base.stacked == []
    worktree.base.gone == []
    git(worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == "ai/5-thing"
    git(worktree.path, "rev-parse", "HEAD") == worktree.base.sha
    Pathname(git(worktree.path, "rev-parse", "--git-common-dir")).realpath == (clone / ".git").realpath
    (worktree.path / "README.md").exist?

    # the clone stays on main, clean, the branch not checked out there
    git(clone, "rev-parse", "--abbrev-ref", "HEAD") == "main"
    git(clone, "status", "--porcelain") == ""
    git(clone, "worktree", "list").lines.size == 2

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
    worktree = checkout.prepare(number: 5, branch: "ai/5-thing", bases: ["ai/1-a", "ai/9-merged-and-deleted", "ai/2-b"], default_branch: "main")

    Then "the worktree has both files, on the node's branch, the merge authored as dev"
    (worktree.path / "a.txt").exist?
    (worktree.path / "b.txt").exist?
    git(worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == "ai/5-thing"
    worktree.base.branch == "ai/2-b"
    worktree.base.stacked == ["ai/1-a", "ai/2-b"]
    worktree.base.gone == ["ai/9-merged-and-deleted"]
    worktree.base.sha == git(worktree.path, "rev-parse", "HEAD")
    git(worktree.path, "log", "-1", "--format=%an").strip == "dev"
    !(clone / "a.txt").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the PR's base is asked of origin when the PR opens: the base while origin has it, the default branch once it is gone" do
    Given "a worktree stood on a dependency branch"
    dir, origin, clone = fixture
    branch_with_file(origin, "ai/1-a", "a.txt")
    worktree = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
      .prepare(number: 5, branch: "ai/5-thing", bases: ["ai/1-a"], default_branch: "main")

    When "the base merges and its branch goes"
    while_present = worktree.pull_request_base
    git(origin, "branch", "-D", "ai/1-a")

    Then
    while_present == "ai/1-a"
    worktree.pull_request_base == "main"
    worktree.base.branch == "ai/1-a"
    worktree.base.default_branch == "main"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "prepare replaces the worktree a previous pass left at the node's path — #{label}" do
    Given "a worktree from an earlier pass, with uncommitted work and a commit on the node's branch"
    dir, origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    earlier = checkout.prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    (earlier.path / "committed.txt").write("x\n")
    earlier.stage_changes
    earlier.commit("earlier pass")
    (earlier.path / "wip.txt").write("wip\n")
    FileUtils.rm_rf(earlier.path) if removed_by_hand

    When
    worktree = checkout.prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")

    Then "the new worktree is at the same path, fresh at origin's main, and the only one besides the clone"
    worktree.path == earlier.path
    !(worktree.path / "wip.txt").exist?
    !(worktree.path / "committed.txt").exist?
    git(worktree.path, "rev-parse", "HEAD") == git(origin, "rev-parse", "main")
    git(worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == "ai/5-thing"
    git(clone, "worktree", "list").lines.size == 2

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                    | removed_by_hand
    "the tree still there"                   | false
    "the tree removed by hand, registered"   | true
  end

  test "remove deletes the worktree and its local branch; the branch lives on at origin" do
    Given "a worktree whose branch was pushed"
    dir, origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    worktree = checkout.prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    (worktree.path / "new.txt").write("new\n")
    worktree.stage_changes
    sha = worktree.commit("pass")
    worktree.push

    When
    checkout.remove(worktree)

    Then
    !worktree.path.exist?
    git(clone, "worktree", "list").lines.size == 1
    git(clone, "branch", "--list", "ai/5-thing") == ""
    git(origin, "rev-parse", "ai/5-thing") == sha

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "two nodes of one repo have two worktrees side by side, each on its own branch" do
    Given
    dir, _origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))

    When
    five = checkout.prepare(number: 5, branch: "ai/5-five", bases: [], default_branch: "main")
    six = checkout.prepare(number: 6, branch: "ai/6-six", bases: [], default_branch: "main")
    (five.path / "five.txt").write("5\n")

    Then
    five.path != six.path
    git(five.path, "rev-parse", "--abbrev-ref", "HEAD") == "ai/5-five"
    git(six.path, "rev-parse", "--abbrev-ref", "HEAD") == "ai/6-six"
    !(six.path / "five.txt").exist?
    git(clone, "worktree", "list").lines.size == 3

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stage_changes sweeps additions, edits and deletions but never a nested checkout's gitlink; commit is authored as dev; push lands the branch on origin" do
    Given "a worktree the agent left changes in, one of them a nested checkout"
    dir, origin, clone = fixture
    checkout = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
    worktree = checkout.prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    (worktree.path / "README.md").write("edited\n")
    (worktree.path / "new.txt").write("new\n")
    (worktree.path / "gone.txt").delete
    nested = worktree.path / ".ai-flow"
    nested.mkpath
    git(nested, "init", "-q")
    (nested / "x").write("x\n")
    git(nested, *IDENTITY, "add", "x")
    git(nested, *IDENTITY, "commit", "-q", "-m", "nested")

    When
    staged = worktree.stage_changes
    sha = worktree.commit("dev plan build-node: Thing\n\nRequested by @me")
    worktree.push

    Then
    staged
    git(worktree.path, "show", "--name-only", "--format=", "HEAD").lines.map(&:strip) == %w[README.md gone.txt new.txt]
    !git(worktree.path, "ls-tree", "HEAD").include?(".ai-flow")
    git(worktree.path, "log", "-1", "--format=%an <%ae>|%s").strip == "dev <dev@d3mlabs>|dev plan build-node: Thing"
    git(origin, "rev-parse", "ai/5-thing") == sha
    (clone / "README.md").read == "readme\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stage_changes on an untouched worktree stages nothing" do
    Given
    dir, _origin, clone = fixture
    worktree = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
      .prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")

    Expect
    !worktree.stage_changes

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a second pass on the branch replaces the previous head on origin, and push never prompts" do
    Given "origin already carries a previous pass's branch"
    dir, origin, clone = fixture
    branch_with_file(origin, "ai/5-thing", "old.txt")
    worktree = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
      .prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    (worktree.path / "fresh.txt").write("fresh\n")
    worktree.stage_changes
    sha = worktree.commit("second pass")

    When
    worktree.push

    Then
    git(origin, "rev-parse", "ai/5-thing") == sha
    !git(origin, "ls-tree", "--name-only", "ai/5-thing").include?("old.txt")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1181: a pass under the App identity cannot push workflows; what
  # it changed under .github/workflows leaves the index as a patch.
  test "withhold_workflows takes the staged workflow changes out of the index and answers their diff; the files stay in the tree, and a commit holds the rest alone" do
    Given "a worktree with a workflow and a lib file staged"
    dir, _origin, clone = fixture
    worktree = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
      .prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    (worktree.path / ".github" / "workflows").mkpath
    (worktree.path / ".github" / "workflows" / "ci.yml").write("on: push\n")
    (worktree.path / "lib.txt").write("lib\n")
    worktree.stage_changes

    When
    patch = worktree.withhold_workflows
    worktree.commit("the rest")

    Then
    patch.start_with?("diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n")
    patch.include?("+on: push\n")
    git(worktree.path, "show", "--name-only", "--format=", "HEAD").lines.map(&:strip) == ["lib.txt"]
    (worktree.path / ".github" / "workflows" / "ci.yml").read == "on: push\n"
    worktree.withhold_workflows.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "withhold_workflows with nothing staged under .github/workflows is nil and leaves the index as it was" do
    Given
    dir, _origin, clone = fixture
    worktree = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
      .prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    (worktree.path / "lib.txt").write("lib\n")
    worktree.stage_changes

    Expect
    worktree.withhold_workflows.nil?
    git(worktree.path, "diff", "--cached", "--name-only") == "lib.txt"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "ensure_clean! passes a fresh worktree and refuses one with #{label}, naming the path" do
    Given
    dir, _origin, clone = fixture
    worktree = Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
      .prepare(number: 5, branch: "ai/5-thing", bases: [], default_branch: "main")
    worktree.ensure_clean!
    (worktree.path / path).write("x\n")

    When
    worktree.ensure_clean!

    Then
    error = raises(Dev::Plan::NodeWorktree::DirtyTreeError)
    error.message.include?(path)
    error.message.include?(worktree.path.to_s)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                | path
    "an untracked file"  | "stray.txt"
    "a modified file"    | "README.md"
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

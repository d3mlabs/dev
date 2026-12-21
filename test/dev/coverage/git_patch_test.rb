# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "dev/lifecycle/git"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::GitPatchTest < Minitest::Test
  GIT_PATCH = Dev::Coverage::GitPatch
  DIFF_BASE = Dev::Coverage::DiffBase
  IDENTITY = ["-c", "user.name=t", "-c", "user.email=t@t"].freeze

  # A repository on `main` with one committed file, `lib/x.rb` of three
  # lines, and a `.gitignore` that ignores `coverage/`.
  #
  # @return [Pathname] its root
  def repository
    root = Pathname(Dir.mktmpdir("git-patch-"))
    git = Dev::Lifecycle::Git.new(root:)
    git.capture(["init", "-q", "-b", "main"])
    (root / "lib").mkpath
    (root / "lib" / "x.rb").write("a\nb\nc\n")
    (root / ".gitignore").write("coverage/\n")
    commit(git, "base")
    root
  end

  # @param git [Dev::Lifecycle::Git]
  # @param message [String]
  # @return [void]
  def commit(git, message)
    git.capture(["add", "-A"])
    git.capture(IDENTITY + ["commit", "-q", "-m", message])
  end

  test "the default base is main when the checkout has no origin/main" do
    Given
    root = repository

    Expect
    GIT_PATCH.new(git: Dev::Lifecycle::Git.new(root:)).default_base == "main"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the default base is origin/main when the checkout has it" do
    Given
    root = repository
    git = Dev::Lifecycle::Git.new(root:)
    git.capture(["update-ref", "refs/remotes/origin/main", "HEAD"])

    Expect
    GIT_PATCH.new(git:).default_base == "origin/main"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "neither default base in the checkout is a refusal naming the fetch and the flag" do
    Given
    root = repository
    git = Dev::Lifecycle::Git.new(root:)
    git.capture(["branch", "-m", "main", "trunk"])

    When
    GIT_PATCH.new(git:).default_base

    Then
    e = raises GIT_PATCH::NoDefaultBaseError
    e.message.include?("neither origin/main nor main is a ref in this checkout")
    e.message.include?("--base <ref>")

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "base resolves a ref to its merge-base with HEAD, so what landed on main after the branch is not the branch's" do
    Given "a branch off main, and main moved on"
    root = repository
    git = Dev::Lifecycle::Git.new(root:)
    fork_point = git.capture(["rev-parse", "HEAD"]).strip
    git.capture(["checkout", "-q", "-b", "feature"])
    (root / "lib" / "x.rb").write("a\nB\nc\n")
    commit(git, "feature")
    git.capture(["checkout", "-q", "main"])
    (root / "lib" / "main_only.rb").write("m\n")
    commit(git, "main moved")
    git.capture(["checkout", "-q", "feature"])
    patches = GIT_PATCH.new(git:)

    When
    base = patches.base("main")
    patch = patches.read(base)

    Then "the fork point is the start, and main's new file is not in the patch"
    base == DIFF_BASE.new(ref: "main", commit: fork_point, merge_base: true)
    base.to_s == "main (merge-base #{fork_point[0, 12]})"
    patch.lines == { Pathname("lib/x.rb") => [2] }

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a base that is not a ref is refused by name" do
    Given
    root = repository
    patches = GIT_PATCH.new(git: Dev::Lifecycle::Git.new(root:))

    When
    patches.base("nope")

    Then
    e = raises GIT_PATCH::BaseNotFoundError
    e.message == "'nope' is not a ref in this checkout"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "with no merge-base in the history (CI's shallow checkout of a merge commit), the base's own tree is the start and the diff is the pull request's" do
    Given "a remote with main and a pull request's merge commit, cloned at depth 1 with main fetched at depth 1"
    remote = repository
    remote_git = Dev::Lifecycle::Git.new(root: remote)
    remote_git.capture(["checkout", "-q", "-b", "feature"])
    (remote / "lib" / "x.rb").write("a\nb\nc\nd\n")
    commit(remote_git, "feature")
    remote_git.capture(["checkout", "-q", "main"])
    (remote / "lib" / "main_only.rb").write("m\n")
    commit(remote_git, "main moved")
    remote_git.capture(["checkout", "-q", "--detach", "main"])
    remote_git.capture(IDENTITY + ["merge", "-q", "--no-ff", "--no-edit", "-m", "Merge PR", "feature"])
    remote_git.capture(["update-ref", "refs/pull/1/merge", "HEAD"])
    main_tip = remote_git.capture(["rev-parse", "main"]).strip
    root = Pathname(Dir.mktmpdir("git-patch-ci-"))
    git = Dev::Lifecycle::Git.new(root:)
    git.capture(["init", "-q"])
    git.capture(["remote", "add", "origin", remote.to_s])
    git.capture(["fetch", "-q", "--depth=1", "origin", "+refs/pull/1/merge:refs/remotes/pull/1/merge"])
    git.capture(["checkout", "-q", "--detach", "refs/remotes/pull/1/merge"])
    git.capture(["fetch", "-q", "--no-tags", "--depth=1", "origin", "main:refs/remotes/origin/main"])
    patches = GIT_PATCH.new(git:)

    When
    base = patches.base(patches.default_base)
    patch = patches.read(base)

    Then "origin/main's tip is the start, said so, and only the feature's line is in the patch"
    base == DIFF_BASE.new(ref: "origin/main", commit: main_tip, merge_base: false)
    base.to_s == "origin/main (its tree: no merge-base with HEAD in this history)"
    patch.lines == { Pathname("lib/x.rb") => [4] }

    Cleanup
    FileUtils.rm_rf(root)
    FileUtils.rm_rf(remote)
  end

  test "read takes the working tree: staged and unstaged changes of tracked files, and every line of an untracked file git does not ignore" do
    Given "a committed change, a staged one, an unstaged one, an untracked file, an ignored one and an empty one"
    root = repository
    git = Dev::Lifecycle::Git.new(root:)
    base = GIT_PATCH.new(git:).base("main")
    (root / "lib" / "x.rb").write("a\nB\nc\n")
    commit(git, "committed")
    (root / "lib" / "staged.rb").write("s1\ns2\n")
    git.capture(["add", "lib/staged.rb"])
    (root / "lib" / "x.rb").write("a\nB\nC\n")
    (root / "lib" / "untracked.rb").write("u1\nu2\nu3")
    (root / "coverage").mkpath
    (root / "coverage" / "lcov.info").write("ignored\n")
    (root / "lib" / "empty.rb").write("")

    When
    patch = GIT_PATCH.new(git:).read(base)

    Then "every change against the base; the unterminated last line counted; nothing of the ignored or the empty file"
    patch.lines == {
      Pathname("lib/staged.rb") => [1, 2],
      Pathname("lib/x.rb") => [2, 3],
      Pathname("lib/untracked.rb") => [1, 2, 3],
    }

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "value semantics: a DiffBase is its ref, commit and kind" do
    Expect
    assert_value_semantics(
      DIFF_BASE.new(ref: "main", commit: "a" * 40, merge_base: true),
      equal_to: DIFF_BASE.new(ref: "main", commit: "a" * 40, merge_base: true),
      unequal_to: [DIFF_BASE.new(ref: "main", commit: "a" * 40, merge_base: false)],
    )
  end
end

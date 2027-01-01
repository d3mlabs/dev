# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"

# A git over a real checkout that logs each write to the shared `.git` —
# a fetch, a `worktree add` — as `[label, verb]` on a shared queue, and
# pauses inside a fetch on `before_fetch` when given one: what stands two
# passes up together and reads the order their writes landed in (dev#1368).
class PausingGit < Dev::Lifecycle::Git
  SHARED_WRITES = %w[fetch worktree].freeze

  def initialize(root:, label:, log:, before_fetch:)
    super(root: root)
    @label = label
    @log = log
    @before_fetch = before_fetch
  end

  def capture(argv, env: {}, stdin: nil)
    verb = argv.first
    @log << [@label, verb] if SHARED_WRITES.include?(verb)
    @before_fetch&.call if verb == "fetch"
    super
  end
end

# Dev::Plan::NodeCheckout and the Dev::Plan::NodeWorktree it adds. The
# two are the adapter over git for a node's pass, so the argv each sends
# its Lifecycle::Git is its contract: what it decides — which bases to
# stack and which to report gone, where the worktree goes, what to take
# out of the index, when to fetch before a push — is read as interactions
# on a mocked git. What git itself answers — a stale worktree
# registration replaced under --force, a gitlink's raw diff line, a
# binary patch that applies back, an empty ls-remote for a deleted
# branch, a lease that holds — is pinned against real repositories at
# the end.
transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeCheckoutTest < Minitest::Test
  include SorbetHelper

  IDENTITY = ["-c", "user.name=t", "-c", "user.email=t@t"].freeze
  DEV_IDENTITY = Dev::Lifecycle::Git::DEV_IDENTITY_ENV
  REPO = "d3mlabs/demo"
  # The demo repo's lock file under the locks dir.
  LOCK_NAME = "d3mlabs--demo"
  ROOT = Pathname("/work/clone")
  COMMON = ROOT / ".git"
  WORKTREE = COMMON / "dev/worktrees/5"
  BRANCH = "ai/5-thing"
  SHA = "c0ffee1234567890c0ffee1234567890c0ffee12"
  ON_ORIGIN = "#{SHA}\trefs/heads/%s\n".freeze
  WORKFLOWS = Dev::Plan::NodeWorktree::WORKFLOWS_DIR
  PATCH = "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+on: push\n"
  COMMIT = ["commit", "-q", "-m", "dev plan build-node: Thing"].freeze
  # `git diff --cached --raw` lines: an added file, then two added gitlinks.
  RAW_FILE = ":000000 100644 0000000 e69de29 A\tnew.txt\n"
  RAW_GITLINKS = ":000000 160000 0000000 1234567 A\t.ai-flow\n:000000 160000 0000000 89abcde A\tvendor/x\n"

  def setup
    super
    @git = typed_mock(Dev::Lifecycle::Git)
    @git.stubs(:root).returns(ROOT)
    @git.stubs(:capture).with(%w[rev-parse --git-common-dir]).returns(".git\n")
    @worktree_git = typed_mock(Dev::Lifecycle::Git)
    @worktree_git.stubs(:root).returns(WORKTREE)
    @worktree_git.stubs(:capture).with(%w[rev-parse HEAD]).returns("#{SHA}\n")
    # The repository locks' dir: real lock files under the test's own dir,
    # whatever the git over them is.
    @locks = Dev::Plan::LockDir.new(dir: Pathname(Dir.mktmpdir("node-checkout-locks-")))
  end

  def teardown
    FileUtils.rm_rf(@locks.dir)
    super
  end

  # --- NodeCheckout ---------------------------------------------------------

  test "worktree_path is <common dir>/dev/worktrees/<n>, the common dir read from git relative to the root" do
    Expect
    checkout.common_dir == COMMON
    checkout.worktree_path(5) == WORKTREE
  end

  test "prepare with no bases fetches the default branch, adds the worktree detached on it and cuts the node's branch there; the base is the default branch at the sha read back" do
    When
    worktree = checkout.prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")

    Then
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    1 * @git.capture(["worktree", "add", "--force", "--detach", WORKTREE.to_s, "origin/main"])
    1 * @worktree_git.capture(["checkout", "-B", BRANCH])
    0 * @git.capture(["ls-remote", "--heads", "origin", anything])
    0 * @worktree_git.capture(["merge", "--no-edit", anything], env: DEV_IDENTITY)
    worktree.path == WORKTREE
    worktree.branch == BRANCH
    worktree.base.serialize == base("main").serialize
  end

  test "prepare stacks on the bases origin still has: detached on the first, the rest merged in as dev; a base gone from origin is reported, never fetched; the PR's base is the last one present" do
    Given "origin has the first and third base; the second was merged and deleted"
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", "ai/1-a"]).returns(format(ON_ORIGIN, "ai/1-a"))
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", "ai/9-gone"]).returns("")
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", "ai/2-b"]).returns(format(ON_ORIGIN, "ai/2-b"))

    When
    worktree = checkout.prepare(number: 5, branch: BRANCH, bases: ["ai/1-a", "ai/9-gone", "ai/2-b"], default_branch: "main")

    Then
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/ai/1-a:refs/remotes/origin/ai/1-a"])
    1 * @git.capture(["worktree", "add", "--force", "--detach", WORKTREE.to_s, "origin/ai/1-a"])
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/ai/2-b:refs/remotes/origin/ai/2-b"])
    1 * @worktree_git.capture(["merge", "--no-edit", "origin/ai/2-b"], env: DEV_IDENTITY)
    1 * @worktree_git.capture(["checkout", "-B", BRANCH])
    0 * @git.capture(["fetch", "-q", "origin", "+refs/heads/ai/9-gone:refs/remotes/origin/ai/9-gone"])
    0 * @git.capture(["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    worktree.base.serialize == { "branch" => "ai/2-b", "sha" => SHA, "stacked" => ["ai/1-a", "ai/2-b"], "gone" => ["ai/9-gone"], "default_branch" => "main" }
  end

  test "prepare with every base gone stands on the default branch, the bases all reported gone" do
    Given
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", "ai/1-a"]).returns("")

    When
    worktree = checkout.prepare(number: 5, branch: BRANCH, bases: ["ai/1-a"], default_branch: "main")

    Then
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    1 * @git.capture(["worktree", "add", "--force", "--detach", WORKTREE.to_s, "origin/main"])
    1 * @worktree_git.capture(["checkout", "-B", BRANCH])
    worktree.base.serialize == { "branch" => "main", "sha" => SHA, "stacked" => [], "gone" => ["ai/1-a"], "default_branch" => "main" }
  end

  test "prepare removes the worktree a previous pass left at the path before adding, and only then — #{label}" do
    Given "a checkout rooted in a real directory, the node's path #{label}"
    dir = Pathname(Dir.mktmpdir("node-checkout-"))
    path = dir / ".git/dev/worktrees/5"
    path.mkpath if left
    @git.stubs(:root).returns(dir)
    @worktree_git.stubs(:root).returns(path)

    When
    checkout.prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")

    Then
    removals * @git.capture(["worktree", "remove", "--force", path.to_s])
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    1 * @git.capture(["worktree", "add", "--force", "--detach", path.to_s, "origin/main"])
    1 * @worktree_git.capture(["checkout", "-B", BRANCH])

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label      | left  | removals
    "present"  | true  | 1
    "absent"   | false | 0
  end

  test "prepare_rework fetches the node's branch, adds the worktree detached on origin's copy of it and checks the branch out there; the base is the default branch at the head's sha — the lease a rework pushes against" do
    Given
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", BRANCH]).returns(format(ON_ORIGIN, BRANCH))

    When
    worktree = checkout.prepare_rework(number: 5, branch: BRANCH, default_branch: "main")

    Then
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/#{BRANCH}:refs/remotes/origin/#{BRANCH}"])
    1 * @git.capture(["worktree", "add", "--force", "--detach", WORKTREE.to_s, "origin/#{BRANCH}"])
    1 * @worktree_git.capture(["checkout", "-B", BRANCH])
    0 * @git.capture(["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    worktree.path == WORKTREE
    worktree.branch == BRANCH
    worktree.base.serialize == { "branch" => "main", "sha" => SHA, "stacked" => [], "gone" => [], "default_branch" => "main" }
  end

  test "prepare_rework of a branch origin no longer has is BranchGoneError naming it, before any fetch or add" do
    Given
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", BRANCH]).returns("")

    When
    checkout.prepare_rework(number: 5, branch: BRANCH, default_branch: "main")

    Then
    error = raises(Dev::Plan::NodeCheckout::BranchGoneError)
    error.message == "origin no longer has #{BRANCH} — nothing to rework"
    0 * @git.capture(["fetch", "-q", "origin", anything])
    0 * @git.capture(["worktree", "add", "--force", "--detach", anything, anything])
  end

  test "head_of fetches the branch and reads its head commit off origin's copy — the sha and the author; a head dev authored is dev's, #{label} is not" do
    Given
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", BRANCH]).returns(format(ON_ORIGIN, BRANCH))
    @git.stubs(:capture).with(["log", "-1", "--format=%H%n%an%n%ae", "origin/#{BRANCH}"]).returns("#{SHA}\n#{name}\n#{email}\n")

    When
    head = checkout.head_of(branch: BRANCH)

    Then
    1 * @git.capture(["fetch", "-q", "origin", "+refs/heads/#{BRANCH}:refs/remotes/origin/#{BRANCH}"])
    head.serialize == { "sha" => SHA, "author_name" => name, "author_email" => email }
    head.by_dev? == by_dev
    head.author == "#{name} <#{email}>"

    Where
    label                                | name  | email              | by_dev
    "dev's own commit"                   | "dev" | "dev@d3mlabs"      | true
    "a person's commit"                  | "Jo"  | "jo@example.com"   | false
    "a commit named dev by another mail" | "dev" | "dev@example.com"  | false
  end

  test "head_of of a branch origin no longer has is BranchGoneError naming it, before any fetch" do
    Given
    @git.stubs(:capture).with(["ls-remote", "--heads", "origin", BRANCH]).returns("")

    When
    checkout.head_of(branch: BRANCH)

    Then
    error = raises(Dev::Plan::NodeCheckout::BranchGoneError)
    error.message == "origin no longer has #{BRANCH} — nothing to rework"
    0 * @git.capture(["fetch", "-q", "origin", anything])
  end

  test "remove deletes the worktree by force and the node's local branch" do
    Given
    worktree = Dev::Plan::NodeWorktree.new(git: @worktree_git, branch: BRANCH, base: base("main"), repository_lock: repository_lock)

    When
    checkout.remove(worktree)

    Then
    1 * @git.capture(["worktree", "remove", "--force", WORKTREE.to_s])
    1 * @git.capture(["branch", "-D", BRANCH])
  end

  test "origin_url is the remote's URL stripped; a checkout git refuses is the typed refusal naming the root" do
    Given
    @git.stubs(:capture).with(["remote", "get-url", "origin"]).returns("git@github.com:d3mlabs/demo.git\n")
    lone = typed_mock(Dev::Lifecycle::Git)
    lone.stubs(:root).returns(Pathname("/work/lone"))
    lone.stubs(:capture).with(["remote", "get-url", "origin"]).raises(Dev::Lifecycle::Git::CommandFailedError, "error: No such remote 'origin'")

    When
    url = checkout.origin_url
    error = assert_raises(Dev::Plan::NodeCheckout::NoOriginError) { Dev::Plan::NodeCheckout.new(git: lone, repository_lock: repository_lock).origin_url }

    Then
    url == "git@github.com:d3mlabs/demo.git"
    error.message == "/work/lone has no origin remote: error: No such remote 'origin'"
  end

  # --- NodeWorktree ---------------------------------------------------------

  test "ensure_clean! passes a tree whose status is empty and refuses one with entries, naming the path and the entries" do
    Given
    @worktree_git.stubs(:capture).with(%w[status --porcelain]).returns("").then.returns(" M README.md\n?? stray.txt\n")

    When
    worktree.ensure_clean!
    error = assert_raises(Dev::Plan::NodeWorktree::DirtyTreeError) { worktree.ensure_clean! }

    Then
    error.message == "#{WORKTREE} has uncommitted changes — a pass starts from a clean tree:\nM README.md\n?? stray.txt"
  end

  test "stage_changes adds everything, then takes each added gitlink back out of the index, and answers whether the index differs from HEAD — #{label}" do
    Given
    @worktree_git.stubs(:capture).with(%w[diff --cached --raw --diff-filter=A]).returns(raw)
    @worktree_git.stubs(:succeeds?).with(%w[diff --cached --quiet]).returns(!staged)

    When
    answer = worktree.stage_changes

    Then
    1 * @worktree_git.capture(%w[add -A])
    resets * @worktree_git.capture(["reset", "-q", "--", ".ai-flow"])
    resets * @worktree_git.capture(["reset", "-q", "--", "vendor/x"])
    0 * @worktree_git.capture(["reset", "-q", "--", "new.txt"])
    answer == staged

    Where
    label                            | raw                     | resets | staged
    "files and nested checkouts"     | RAW_FILE + RAW_GITLINKS | 1      | true
    "files alone"                    | RAW_FILE                | 0      | true
    "nothing added, nothing changed" | ""                      | 0      | false
  end

  test "withhold_workflows answers the staged diff under .github/workflows and resets it out of the index; nothing staged there is nil and the index is left alone" do
    Given
    @worktree_git.stubs(:capture).with(["diff", "--cached", "--binary", "--", WORKFLOWS]).returns(PATCH).then.returns("")

    When
    withheld = worktree.withhold_workflows
    nothing = worktree.withhold_workflows

    Then
    1 * @worktree_git.capture(["reset", "-q", "--", WORKFLOWS])
    withheld == PATCH
    nothing.nil?
  end

  test "staged? is whether the index differs from HEAD, read off git's exit alone" do
    Given
    @worktree_git.stubs(:succeeds?).with(%w[diff --cached --quiet]).returns(false).then.returns(true)

    Expect
    worktree.staged? == true
    worktree.staged? == false
  end

  test "strip_workflows takes the head's workflow changes over the base out of the commit — the index reset to the base's workflows, the head amended as dev, kept even when emptied — and answers the diff; a head touching no workflow is nil and nothing moves" do
    Given
    @worktree_git.stubs(:capture).with(["diff", "--binary", SHA, "HEAD", "--", WORKFLOWS]).returns(PATCH).then.returns("")

    When
    stripped = worktree.strip_workflows(since: SHA)
    nothing = worktree.strip_workflows(since: SHA)

    Then
    1 * @worktree_git.capture(["reset", "-q", SHA, "--", WORKFLOWS])
    1 * @worktree_git.capture(%w[commit -q --amend --no-edit --allow-empty], env: DEV_IDENTITY)
    stripped == PATCH
    nothing.nil?
  end

  test "apply hands the patch to git apply --index on stdin" do
    When
    worktree.apply(PATCH)

    Then
    1 * @worktree_git.capture(%w[apply --index -], stdin: PATCH)
  end

  test "commit records the message under the identity given — dev's unless told — #{label}, and answers the sha read back" do
    When
    sha = worktree.commit("dev plan build-node: Thing", **options)

    Then
    1 * @worktree_git.capture(argv, env: identity)
    sha == SHA

    Where
    label                              | options               | argv                       | identity
    "as dev"                           | {}                    | COMMIT                     | DEV_IDENTITY
    "empty, as dev"                    | { allow_empty: true } | COMMIT + ["--allow-empty"] | DEV_IDENTITY
    "as the operator, by their config" | { identity: {} }      | COMMIT                     | {}
  end

  test "push fetches the branch first when origin has it — the lease to push against — and never when it does not; the push is force-with-lease either way" do
    Given
    @worktree_git.stubs(:capture).with(["ls-remote", "--heads", "origin", BRANCH]).returns(on_origin)

    When
    worktree.push

    Then
    fetches * @worktree_git.capture(["fetch", "-q", "origin", "+refs/heads/#{BRANCH}:refs/remotes/origin/#{BRANCH}"])
    1 * @worktree_git.capture(["push", "--force-with-lease", "origin", BRANCH])

    Where
    on_origin                   | fetches
    format(ON_ORIGIN, BRANCH)   | 1
    ""                          | 0
  end

  test "push with a lease names the remote head it replaces and asks origin nothing first: the pass knows the head it stood on" do
    When
    worktree.push(lease: SHA)

    Then
    1 * @worktree_git.capture(["push", "--force-with-lease=#{BRANCH}:#{SHA}", "origin", BRANCH])
    0 * @worktree_git.capture(["ls-remote", "--heads", "origin", BRANCH])
    0 * @worktree_git.capture(["fetch", "-q", "origin", anything])
  end

  test "rebase starts a Rebase of this worktree onto the branch given and answers it" do
    Given
    @worktree_git.stubs(:capture).with(["fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main"]).returns("")
    @worktree_git.stubs(:capture).with(%w[rev-parse origin/main]).returns("#{SHA}\n")
    @worktree_git.stubs(:capture).with(%w[merge-base origin/main HEAD]).returns("#{SHA}\n")
    @worktree_git.stubs(:capture).with(["cherry", "origin/main", "HEAD", SHA]).returns("")
    @worktree_git.stubs(:capture).with(["log", "-z", "--reverse", "--format=%B", "#{SHA}..HEAD"]).returns("one\n")
    @worktree_git.stubs(:capture).with(["rebase", "--onto", "origin/main", SHA], env: anything).returns("")

    When
    rebase = worktree.rebase(onto: "main")

    Then
    rebase.base == "main"
    rebase.base_head == SHA
    !rebase.in_progress?
  end

  test "pull_request_base is the base while origin has it and the default branch once it is gone; the default branch itself is never asked of origin — #{label}" do
    When
    target = worktree(base(base_branch)).pull_request_base

    Then
    asks * @worktree_git.capture(["ls-remote", "--heads", "origin", base_branch]) >> on_origin
    target == answer

    Where
    label                | base_branch | on_origin                   | asks | answer
    "the base on origin" | "ai/1-a"    | format(ON_ORIGIN, "ai/1-a") | 1    | "ai/1-a"
    "the base gone"      | "ai/1-a"    | ""                          | 1    | "main"
    "the default branch" | "main"      | ""                          | 0    | "main"
  end

  test "push_onto advances another remote branch to this one, fast-forward only" do
    When
    worktree.push_onto("dev-plan/apply-workflows/41")

    Then
    1 * @worktree_git.capture(["push", "origin", "#{BRANCH}:refs/heads/dev-plan/apply-workflows/41"])
  end

  # --- what git answers: real repositories --------------------------------

  test "over a real clone: the worktree is added under the clone's common dir, on the node's branch at origin's default branch, the clone left on main and clean" do
    Given
    dir, origin, clone = fixture
    checkout = real_checkout(clone)

    When
    worktree = checkout.prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")

    Then
    worktree.path == clone / ".git/dev/worktrees/5"
    worktree.base.sha == git(origin, "rev-parse", "main")
    git(worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == BRANCH
    Pathname(git(worktree.path, "rev-parse", "--git-common-dir")).realpath == (clone / ".git").realpath
    (worktree.path / "README.md").exist?
    git(clone, "rev-parse", "--abbrev-ref", "HEAD") == "main"
    git(clone, "status", "--porcelain") == ""
    git(clone, "worktree", "list").lines.size == 2

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real clone: two passes standing up together hold the checkout's repository lock in turn — the second is told the lock's path once while the first " \
       "holds it, its fetch and add wait for the first's, and both worktrees stand at origin's main; the lock is free after (dev#1368)" do
    Given "the first pass's git pauses inside its fetch — the lock held — until the second pass is seen waiting on it"
    dir, origin, clone = fixture
    log = Queue.new
    first_fetching = Queue.new
    second_seen_waiting = Queue.new
    first_git = PausingGit.new(root: clone, label: :first, log: log, before_fetch: lambda do
      first_fetching << :fetching
      second_seen_waiting.pop(timeout: 5)
    end)
    second_git = PausingGit.new(root: clone, label: :second, log: log, before_fetch: nil)
    first = Dev::Plan::NodeCheckout.new(git: first_git, repository_lock: repository_lock)
    told = []
    held_while_waiting = nil
    waiting = lambda do |path|
      told << path
      held_while_waiting = @locks.take(LOCK_NAME).nil?
      second_seen_waiting << :seen
    end
    second = Dev::Plan::NodeCheckout.new(git: second_git, repository_lock: repository_lock(waiting: waiting))

    When "the first stands up on a thread; once it is inside its fetch, the second stands up here"
    first_thread = Thread.new { first.prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main") }
    first_fetching.pop(timeout: 5)
    second_worktree = second.prepare(number: 6, branch: "ai/6-other", bases: [], default_branch: "main")
    first_worktree = first_thread.value
    free_after = @locks.take(LOCK_NAME)

    Then "the second waited on the lock the first held, said so once naming the path, and wrote the shared .git only after the first's writes"
    told == [@locks.path(LOCK_NAME)]
    held_while_waiting
    Array.new(log.size) { log.pop } == [[:first, "fetch"], [:first, "worktree"], [:second, "fetch"], [:second, "worktree"]]
    first_worktree.base.sha == git(origin, "rev-parse", "main")
    second_worktree.base.sha == git(origin, "rev-parse", "main")
    git(first_worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == BRANCH
    git(second_worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == "ai/6-other"
    git(clone, "worktree", "list").lines.size == 3
    free_after.is_a?(File)

    Cleanup
    free_after&.close
    first_thread&.join
    FileUtils.rm_rf(dir)
  end

  test "over a real clone: a worktree a previous pass left — #{label} — is replaced at the same path, fresh at origin's main, under --force" do
    Given "a worktree from an earlier pass, with uncommitted work and a commit on the node's branch"
    dir, origin, clone = fixture
    checkout = real_checkout(clone)
    earlier = checkout.prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")
    (earlier.path / "committed.txt").write("x\n")
    earlier.stage_changes
    earlier.commit("earlier pass")
    (earlier.path / "wip.txt").write("wip\n")
    FileUtils.rm_rf(earlier.path) if removed_by_hand

    When
    worktree = checkout.prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")

    Then
    worktree.path == earlier.path
    !(worktree.path / "wip.txt").exist?
    !(worktree.path / "committed.txt").exist?
    git(worktree.path, "rev-parse", "HEAD") == git(origin, "rev-parse", "main")
    git(clone, "worktree", "list").lines.size == 2

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                  | removed_by_hand
    "the tree still there"                 | false
    "the tree removed by hand, registered" | true
  end

  test "over a real clone: prepare_rework stands the worktree on origin's copy of the node's branch, the branch checked out there at that head, the base's sha that head" do
    Given "origin carries the node's branch from an earlier pass"
    dir, origin, clone = fixture
    branch_with_file(origin, BRANCH, "earlier.txt")
    checkout = real_checkout(clone)

    When
    worktree = checkout.prepare_rework(number: 5, branch: BRANCH, default_branch: "main")

    Then
    worktree.path == clone / ".git/dev/worktrees/5"
    git(worktree.path, "rev-parse", "--abbrev-ref", "HEAD") == BRANCH
    git(worktree.path, "rev-parse", "HEAD") == git(origin, "rev-parse", BRANCH)
    worktree.base.sha == git(origin, "rev-parse", BRANCH)
    worktree.base.branch == "main"
    (worktree.path / "earlier.txt").exist?
    git(clone, "rev-parse", "--abbrev-ref", "HEAD") == "main"
    git(clone, "status", "--porcelain") == ""

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real clone: a nested checkout's gitlink is what git's raw diff calls 160000, and the sweep leaves it out of the commit" do
    Given "a worktree the agent left changes in, one of them a nested checkout"
    dir, _origin, clone = fixture
    worktree = real_checkout(clone)
      .prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")
    (worktree.path / "new.txt").write("new\n")
    nested = worktree.path / ".ai-flow"
    nested.mkpath
    git(nested, "init", "-q")
    (nested / "x").write("x\n")
    git(nested, *IDENTITY, "add", "x")
    git(nested, *IDENTITY, "commit", "-q", "-m", "nested")

    When
    staged = worktree.stage_changes
    worktree.commit("pass")

    Then
    staged
    git(worktree.path, "show", "--name-only", "--format=", "HEAD") == "new.txt"
    git(worktree.path, "log", "-1", "--format=%an <%ae>") == "dev <dev@d3mlabs>"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real clone: the workflow patch withheld is what git apply --index takes back, the files never leaving the tree" do
    Given "a worktree with a workflow and a lib file staged"
    dir, _origin, clone = fixture
    worktree = real_checkout(clone)
      .prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")
    (worktree.path / WORKFLOWS).mkpath
    (worktree.path / WORKFLOWS / "ci.yml").write("on: push\n")
    (worktree.path / "lib.txt").write("lib\n")
    worktree.stage_changes

    When "the rest is committed without the workflow, then the patch is applied back and committed"
    patch = worktree.withhold_workflows
    worktree.commit("the rest")
    (worktree.path / WORKFLOWS / "ci.yml").delete
    worktree.apply(patch)
    worktree.commit("the workflow")

    Then
    git(worktree.path, "show", "--name-only", "--format=", "HEAD~1") == "lib.txt"
    git(worktree.path, "show", "--name-only", "--format=", "HEAD") == "#{WORKFLOWS}/ci.yml"
    (worktree.path / WORKFLOWS / "ci.yml").read == "on: push\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real clone: strip_workflows takes a workflow added by the head commit out of it — the file left untracked in the tree, the rest of the commit kept — and the diff it answers is what git apply --index takes back" do
    Given "the node's branch on origin, one commit adding a workflow and a lib file; the worktree on it"
    dir, origin, clone = fixture
    branch_with_files(origin, BRANCH, { "#{WORKFLOWS}/ci.yml" => "on: push\n", "lib.txt" => "lib\n" })
    worktree = real_checkout(clone)
      .prepare_rework(number: 5, branch: BRANCH, default_branch: "main")
    main = git(origin, "rev-parse", "main")

    When
    stripped = worktree.strip_workflows(since: main)
    status = git(worktree.path, "status", "--porcelain")

    Then "the head is still one commit above main, without the workflow; the file stands untracked; the patch applies back"
    git(worktree.path, "rev-parse", "HEAD~1") == main
    git(worktree.path, "show", "--name-only", "--format=", "HEAD") == "lib.txt"
    git(worktree.path, "log", "-1", "--format=%cn <%ce>") == "dev <dev@d3mlabs>"
    status == "?? .github/"
    (worktree.path / WORKFLOWS / "ci.yml").read == "on: push\n"
    stripped.include?("+++ b/#{WORKFLOWS}/ci.yml")
    worktree.stage_changes
    worktree.withhold_workflows == stripped
    !worktree.staged?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real clone: strip_workflows of a head touching no workflow moves nothing" do
    Given
    dir, origin, clone = fixture
    branch_with_file(origin, BRANCH, "lib.txt")
    worktree = real_checkout(clone)
      .prepare_rework(number: 5, branch: BRANCH, default_branch: "main")
    head = git(worktree.path, "rev-parse", "HEAD")

    When
    stripped = worktree.strip_workflows(since: git(origin, "rev-parse", "main"))

    Then
    stripped.nil?
    git(worktree.path, "rev-parse", "HEAD") == head
    git(worktree.path, "status", "--porcelain") == ""

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real origin: a deleted branch is an empty ls-remote, so the PR's base falls back to the default branch once the base merges" do
    Given "a worktree stood on a dependency branch"
    dir, origin, clone = fixture
    branch_with_file(origin, "ai/1-a", "a.txt")
    worktree = real_checkout(clone)
      .prepare(number: 5, branch: BRANCH, bases: ["ai/1-a"], default_branch: "main")

    When "the base merges and its branch goes"
    while_present = worktree.pull_request_base
    git(origin, "branch", "-D", "ai/1-a")

    Then
    (worktree.path / "a.txt").exist?
    while_present == "ai/1-a"
    worktree.pull_request_base == "main"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "over a real origin: a second pass's push replaces the previous head under the lease its fetch took, without a prompt; the fetch went under the repository lock" do
    Given "origin already carries a previous pass's branch"
    dir, origin, clone = fixture
    branch_with_file(origin, BRANCH, "old.txt")
    worktree = real_checkout(clone)
      .prepare(number: 5, branch: BRANCH, bases: [], default_branch: "main")
    (worktree.path / "fresh.txt").write("fresh\n")
    worktree.stage_changes
    sha = worktree.commit("second pass")
    FileUtils.rm_rf(@locks.dir)

    When
    worktree.push

    Then
    git(origin, "rev-parse", BRANCH) == sha
    !git(origin, "ls-tree", "--name-only", BRANCH).include?("old.txt")
    @locks.path(LOCK_NAME).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  private

  # The checkout under test over the mocked git, the worktree's git the
  # mocked one too.
  #
  # @return [Dev::Plan::NodeCheckout]
  def checkout
    Dev::Plan::NodeCheckout.new(git: @git, repository_lock: repository_lock, gits: ->(_root) { @worktree_git })
  end

  # The checkout over a real clone, its lock under the test's locks dir.
  #
  # @param clone [Pathname]
  # @return [Dev::Plan::NodeCheckout]
  def real_checkout(clone)
    Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone), repository_lock: repository_lock)
  end

  # @param waiting [Proc, nil] told the lock's path before a wait
  # @return [Dev::Plan::RepositoryLock] the demo repo's lock under the test's locks dir
  def repository_lock(waiting: nil)
    Dev::Plan::RepositoryLock.new(locks: @locks, owner_repo: REPO, waiting: waiting)
  end

  # @param branch [String] the PR's base
  # @return [Dev::Plan::NodeWorktree::Base] stood on `branch` at SHA, main the default
  def base(branch)
    Dev::Plan::NodeWorktree::Base.new(branch: branch, sha: SHA, stacked: branch == "main" ? [] : [branch], gone: [], default_branch: "main")
  end

  # @param stood_on [Dev::Plan::NodeWorktree::Base]
  # @return [Dev::Plan::NodeWorktree] over the mocked worktree git
  def worktree(stood_on = base("main"))
    Dev::Plan::NodeWorktree.new(git: @worktree_git, branch: BRANCH, base: stood_on, repository_lock: repository_lock)
  end

  # A bare origin with `main` (README.md) and a clone of it.
  #
  # @return [Array(Pathname, Pathname, Pathname)] the temp dir, the origin, the clone
  def fixture
    dir = Pathname(Dir.mktmpdir("node-checkout-"))
    seed = dir / "seed"
    seed.mkpath
    git(seed, "init", "-q", "-b", "main")
    (seed / "README.md").write("readme\n")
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
    branch_with_files(origin, branch, { file => "#{file}\n" })
  end

  # Add a branch to origin, one commit ahead of main adding `files`
  # (relative path → content).
  def branch_with_files(origin, branch, files)
    work = Pathname(Dir.mktmpdir("branch-"))
    system("git", "clone", "-q", origin.to_s, work.to_s, exception: true)
    git(work, "checkout", "-q", "-b", branch)
    files.each do |file, content|
      (work / file).dirname.mkpath
      (work / file).write(content)
    end
    git(work, *IDENTITY, "add", "-A")
    git(work, *IDENTITY, "commit", "-q", "-m", files.keys.join(", "))
    git(work, "push", "-q", "origin", branch)
  ensure
    FileUtils.rm_rf(work)
  end

  def git(root, *args)
    Dev::Lifecycle::Git.new(root: root).capture(args).strip
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# The cut's decisions over a Git answering by argv: what the plan reads
# from the checkout, what each step asks git to do, what is refused. The
# root is a real directory, since the bump reads and writes VERSION and
# its Gemfile.lock mirror there. Two tests keep a real repository with a
# bare origin — the full cut and push, and the resume — so the argv the
# mocks answer stays the argv git answers.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ReleaseCutTest < Minitest::Test
  include SorbetHelper

  CUT = Dev::Lifecycle::ReleaseCut
  TAG = Dev::Lifecycle::ReleaseTag
  V120 = TAG.new("1.2.0")
  HEAD = "0123456789abcdef0123456789abcdef01234567"
  OLDER = "fedcba9876543210fedcba9876543210fedcba98"
  IN_SYNC = CUT::Drift.new(upstream: "origin/main", ahead: 0, behind: 0)
  BUMP = CUT::VersionBump.new(from: "1.1.0", to: "1.2.0")

  # The argv the cut speaks to git.
  HAS_COMMIT = ["rev-parse", "--verify", "--quiet", "HEAD"].freeze
  STATUS = ["status", "--porcelain"].freeze
  BRANCH = ["branch", "--show-current"].freeze
  HEAD_SHA = ["rev-parse", "HEAD"].freeze

  def setup
    @root = Pathname(Dir.mktmpdir("release-cut-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def tag_exists(name)
    ["rev-parse", "--verify", "--quiet", "refs/tags/#{name}"]
  end

  def tag_commit(name)
    ["rev-parse", "--verify", "#{name}^{commit}"]
  end

  def previous_of(name)
    ["describe", "--tags", "--abbrev=0", "--exclude", name, "HEAD"]
  end

  def log_since(previous)
    ["log", "--oneline", "--no-merges", "--topo-order", "#{previous}..HEAD"]
  end

  def upstream_exists(branch)
    ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}"]
  end

  def drift_of(branch)
    ["rev-list", "--left-right", "--count", "origin/#{branch}...HEAD"]
  end

  def a_plan(tag: V120, branch: "main", sha: HEAD, resuming: false, bump: nil, previous: nil, commits: [], drift: IN_SYNC)
    CUT::Plan.new(tag:, branch:, sha:, resuming:, bump:, previous:, commits:, drift:)
  end

  # A checkout with one commit, pushed to a bare origin beside it; the
  # Git over it, for the two tests on a real repository.
  def real_checkout
    @origin = @root / "origin.git"
    checkout = @root / "checkout"
    Dev::Lifecycle::Git.new(root: @root).capture(["init", "-q", "--bare", @origin.to_s])
    checkout.mkpath
    git = Dev::Lifecycle::Git.new(root: checkout)
    git.capture(["init", "-q", "-b", "main"])
    git.capture(["config", "user.name", "t"])
    git.capture(["config", "user.email", "t@t"])
    (checkout / "a.txt").write("a\n")
    git.capture(["add", "a.txt"])
    git.capture(["commit", "-q", "-m", "one"])
    git.capture(["remote", "add", "origin", @origin.to_s])
    git.capture(["push", "-q", "-u", "origin", "main"])
    git
  end

  def commit_version(git, version)
    (git.root / "VERSION").write("#{version}\n")
    git.capture(["add", "VERSION"])
    git.capture(["commit", "-q", "-m", "version #{version}"])
  end

  def head_of(git)
    git.capture(HEAD_SHA).strip
  end

  def tag_sha(git, name)
    git.capture(["rev-parse", "#{name}^{commit}"]).strip
  end

  def remote_refs
    Dev::Lifecycle::Git.new(root: @origin).capture(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/", "refs/tags/"])
      .lines.to_h { |line| line.strip.split(" ", 2) }
  end

  test "the plan reads the checkout through git: the branch, HEAD, the bump from VERSION, the previous tag and the non-merge " \
       "commits since it in topological order, the drift from origin as last fetched" do
    Given "VERSION at 1.1.0; v1.1.0 on an ancestor with three commits since, one of them unpushed"
    (@root / "VERSION").write("1.1.0\n")
    git = typed_mock(Dev::Lifecycle::Git)

    When
    plan = CUT.new(git:).plan(V120)

    Then "the notes are the log's lines, merges left out and the branch's commits together"
    _ * git.root >> @root
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    _ * git.capture(BRANCH) >> "main\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    _ * git.succeeds?(tag_exists("v1.2.0")) >> false
    _ * git.succeeds?(previous_of("v1.2.0")) >> true
    _ * git.capture(previous_of("v1.2.0")) >> "v1.1.0\n"
    _ * git.capture(log_since("v1.1.0")) >> "abc1236 feature b\nabc1235 feature a\nabc1234 main side\n"
    _ * git.succeeds?(upstream_exists("main")) >> true
    _ * git.capture(drift_of("main")) >> "0\t1\n"
    plan == a_plan(
      bump: BUMP, previous: "v1.1.0", commits: ["abc1236 feature b", "abc1235 feature a", "abc1234 main side"],
      drift: CUT::Drift.new(upstream: "origin/main", ahead: 1, behind: 0),
    )
    plan.notes == "abc1236 feature b\nabc1235 feature a\nabc1234 main side"
  end

  test "the bump is the version in source against the release's — #{what}; a first release has no previous tag, no commits, stock notes" do
    Given
    (@root / "VERSION").write("#{declared}\n") if declared
    git = typed_mock(Dev::Lifecycle::Git)

    When
    plan = CUT.new(git:).plan(V120)

    Then
    _ * git.root >> @root
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    _ * git.capture(BRANCH) >> "main\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    _ * git.succeeds?(tag_exists("v1.2.0")) >> false
    _ * git.succeeds?(previous_of("v1.2.0")) >> false
    0 * git.capture(previous_of("v1.2.0"))
    _ * git.succeeds?(upstream_exists("main")) >> true
    _ * git.capture(drift_of("main")) >> "0\t0\n"
    plan == a_plan(bump:)
    plan.notes == "Release v1.2.0."

    Where
    what                                   | declared | bump
    "no VERSION file: tagged as it is"     | nil      | nil
    "VERSION behind the release: bumped"   | "1.1.0"  | BUMP
    "VERSION already the release's: as is" | "1.2.0"  | nil
  end

  test "a tag already on HEAD resumes: the plan says so and bumps nothing, whatever VERSION reads" do
    Given
    (@root / "VERSION").write("1.1.0\n")
    git = typed_mock(Dev::Lifecycle::Git)

    When
    plan = CUT.new(git:).plan(V120)

    Then
    _ * git.root >> @root
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    _ * git.capture(BRANCH) >> "main\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    _ * git.succeeds?(tag_exists("v1.2.0")) >> true
    _ * git.capture(tag_commit("v1.2.0")) >> "#{HEAD}\n"
    _ * git.succeeds?(previous_of("v1.2.0")) >> false
    _ * git.succeeds?(upstream_exists("main")) >> true
    _ * git.capture(drift_of("main")) >> "0\t0\n"
    plan == a_plan(resuming: true)
  end

  test "a tag that exists on another commit is refused: that version is cut" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).plan(V120)

    Then
    _ * git.root >> @root
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    _ * git.capture(BRANCH) >> "main\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    _ * git.succeeds?(tag_exists("v1.2.0")) >> true
    _ * git.capture(tag_commit("v1.2.0")) >> "#{OLDER}\n"
    error = raises(CUT::TagElsewhereError)
    error.message.include?("v1.2.0 already tags #{OLDER[0, 12]}, not HEAD (#{HEAD[0, 12]})")
  end

  test "the drift is the branch against origin/<branch> as last fetched, never a fetch (dev#514): #{what}" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    plan = CUT.new(git:).plan(V120)

    Then "rev-list's left count is what origin has that HEAD lacks, its right what HEAD has unpushed"
    _ * git.root >> @root
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    _ * git.capture(BRANCH) >> "main\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    _ * git.succeeds?(tag_exists("v1.2.0")) >> false
    _ * git.succeeds?(previous_of("v1.2.0")) >> false
    _ * git.succeeds?(upstream_exists("main")) >> true
    _ * git.capture(drift_of("main")) >> "#{counts}\n"
    plan.drift == CUT::Drift.new(upstream: "origin/main", ahead:, behind:)
    plan.drift.to_s == described

    Where
    what                                | counts | ahead | behind | described
    "in sync"                           | "0\t0" | 0     | 0      | "in sync with origin/main"
    "one commit unpushed"               | "0\t1" | 1     | 0      | "1 ahead of origin/main, unpushed"
    "two commits behind the last fetch" | "2\t0" | 0     | 2      | "2 behind origin/main as last fetched"
    "diverged"                          | "1\t1" | 1     | 1      | "1 ahead, 1 behind origin/main as last fetched"
  end

  test "a branch origin was never fetched for has no drift to read: the base says so (dev#514)" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    plan = CUT.new(git:).plan(TAG.new("1.2.1"))

    Then
    _ * git.root >> @root
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    _ * git.capture(BRANCH) >> "1.x\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    _ * git.succeeds?(tag_exists("v1.2.1")) >> false
    _ * git.succeeds?(previous_of("v1.2.1")) >> false
    _ * git.succeeds?(upstream_exists("1.x")) >> false
    0 * git.capture(drift_of("1.x"))
    plan.branch == "1.x"
    plan.drift == CUT::Drift.new(upstream: "origin/1.x", ahead: nil, behind: nil)
    plan.drift.to_s == "origin/1.x never fetched"
  end

  test "cut! is the bump then the tag: the version written into VERSION and its Gemfile.lock mirror, both committed, HEAD tagged" do
    Given "a gem whose lock records it at the version in source"
    (@root / "VERSION").write("1.1.0\n")
    (@root / "Gemfile.lock").write("PATH\n  remote: .\n  specs:\n    dev (1.1.0)\n      cli-ui (~> 2.0)\n\nGEM\n  specs:\n    cli-ui (2.7.0)\n")
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).cut!(a_plan(bump: BUMP))
    lock = (@root / "Gemfile.lock").read

    Then
    _ * git.root >> @root
    1 * git.capture(["add", "--", "VERSION", "Gemfile.lock"])
    1 * git.capture(["commit", "-q", "-m", "Bump version to 1.2.0"])
    1 * git.capture(["tag", "v1.2.0"])
    (@root / "VERSION").read == "1.2.0\n"
    lock.include?("    dev (1.2.0)\n")
    !lock.include?("1.1.0")
  end

  test "the cut is two steps the verb names one by one: bump! commits the version and tags nothing, tag! tags and writes nothing" do
    Given
    (@root / "VERSION").write("1.1.0\n")
    git = typed_mock(Dev::Lifecycle::Git)
    cut = CUT.new(git:)
    plan = a_plan(bump: BUMP)

    When
    cut.bump!(plan)
    version_after_bump = (@root / "VERSION").read
    cut.tag!(plan)

    Then
    _ * git.root >> @root
    1 * git.capture(["add", "--", "VERSION"])
    1 * git.capture(["commit", "-q", "-m", "Bump version to 1.2.0"])
    1 * git.capture(["tag", "v1.2.0"])
    version_after_bump == "1.2.0\n"
  end

  test "a plan without a bump only tags: no version written, nothing committed" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).cut!(a_plan(tag: TAG.new("0.1.0")))

    Then
    0 * git.root
    1 * git.capture(["tag", "v0.1.0"])
    !(@root / "VERSION").exist?
  end

  test "a resuming plan moves nothing: cut! asks git for nothing, even with a bump to make" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).cut!(a_plan(resuming: true, bump: BUMP))

    Then
    0 * git.capture
    0 * git.root
  end

  test "push! publishes the branch and the tag to origin" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).push!(a_plan)

    Then
    1 * git.capture(["push", "-q", "origin", "main"])
    1 * git.capture(["push", "-q", "origin", "refs/tags/v1.2.0"])
  end

  test "a push the remote refuses is git's own failure: the tag's push never follows the branch's" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).push!(a_plan)

    Then
    1 * git.capture(["push", "-q", "origin", "main"]) >> raises(Dev::Lifecycle::Git::CommandFailedError)
    0 * git.capture(["push", "-q", "origin", "refs/tags/v1.2.0"])
    raises(Dev::Lifecycle::Git::CommandFailedError)
  end

  test "sha is the commit the tag points at — what release.json records" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    sha = CUT.new(git:).sha(V120)

    Then
    1 * git.capture(tag_commit("v1.2.0")) >> "#{HEAD}\n"
    sha == HEAD
  end

  test "cut_at_head? is the resume question alone — #{what}: never a refusal (dev#901)" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    answer = CUT.new(git:).cut_at_head?(V120)

    Then
    _ * git.succeeds?(tag_exists("v1.2.0")) >> exists
    _ * git.capture(tag_commit("v1.2.0")) >> "#{tagged}\n"
    _ * git.capture(HEAD_SHA) >> "#{HEAD}\n"
    answer == expected

    Where
    what                    | exists | tagged | expected
    "the tag is on HEAD"    | true   | HEAD   | true
    "the tag is elsewhere"  | true   | OLDER  | false
    "there is no tag"       | false  | nil    | false
  end

  test "a dirty tree is refused before anything else is read, with git's status" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).plan(V120)

    Then
    _ * git.succeeds?(HAS_COMMIT) >> true
    1 * git.capture(STATUS) >> " M a.txt\n?? new.txt\n"
    0 * git.capture(BRANCH)
    error = raises(CUT::DirtyTreeError)
    error.message.end_with?("a release is cut from what is committed:\nM a.txt\n?? new.txt")
  end

  test "a detached HEAD is refused: there is no branch to publish, and no tag is looked for" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).plan(V120)

    Then
    _ * git.succeeds?(HAS_COMMIT) >> true
    _ * git.capture(STATUS) >> ""
    1 * git.capture(BRANCH) >> "\n"
    0 * git.succeeds?(tag_exists("v1.2.0"))
    raises(CUT::DetachedHeadError)
  end

  test "a directory that is not a checkout with a commit is refused before its status is asked" do
    Given
    git = typed_mock(Dev::Lifecycle::Git)

    When
    CUT.new(git:).plan(V120)

    Then
    _ * git.root >> @root
    1 * git.succeeds?(HAS_COMMIT) >> false
    0 * git.capture(STATUS)
    error = raises(CUT::NotACheckoutError)
    error.message.include?("#{@root} is not a git checkout with a commit")
  end

  test "against a real repository with a bare origin: the plan bumps VERSION; cut! commits the bump and tags; push! publishes branch and tag" do
    Given "the version in source behind the release, and a previous tag with one commit since"
    git = real_checkout
    cut = CUT.new(git:)
    commit_version(git, "1.1.0")
    git.capture(["tag", "v1.1.0"])
    git.capture(["push", "-q", "origin", "main", "refs/tags/v1.1.0"])
    previous = head_of(git)
    (git.root / "b.txt").write("b\n")
    git.capture(["add", "b.txt"])
    git.capture(["commit", "-q", "-m", "add b"])
    before = head_of(git)

    When
    plan = cut.plan(V120)
    cut.cut!(plan)
    cut.push!(plan)
    head = head_of(git)

    Then "the plan read the branch, the bump and the notes before anything moved; " \
         "one bump commit on top of the branch, tagged, both on origin; the tag's commit is what sha answers"
    plan == a_plan(
      sha: before, bump: BUMP, previous: "v1.1.0", commits: ["#{before[0, 7]} add b"],
      drift: CUT::Drift.new(upstream: "origin/main", ahead: 1, behind: 0),
    )
    (git.root / "VERSION").read == "1.2.0\n"
    git.capture(["log", "-1", "--format=%s"]).strip == "Bump version to 1.2.0"
    head != before
    tag_sha(git, "v1.2.0") == head
    cut.sha(V120) == head
    git.capture(STATUS).empty?
    remote_refs == { "refs/heads/main" => head, "refs/tags/v1.2.0" => head, "refs/tags/v1.1.0" => previous }
  end

  test "against a real repository, a run whose cut landed resumes: the plan says so, cut! moves nothing, push! replays idempotently" do
    Given "a cut that was tagged but never pushed"
    git = real_checkout
    cut = CUT.new(git:)
    commit_version(git, "1.1.0")
    cut.cut!(cut.plan(V120))
    tagged = head_of(git)

    When
    plan = cut.plan(V120)
    cut.cut!(plan)
    cut.push!(plan)
    cut.push!(plan)

    Then "no second bump, no second tag; origin has the one cut"
    plan == a_plan(sha: tagged, resuming: true, drift: CUT::Drift.new(upstream: "origin/main", ahead: 2, behind: 0))
    cut.cut_at_head?(V120)
    head_of(git) == tagged
    (git.root / "VERSION").read == "1.2.0\n"
    git.capture(["log", "--oneline"]).lines.size == 3
    remote_refs == { "refs/heads/main" => tagged, "refs/tags/v1.2.0" => tagged }
  end
end

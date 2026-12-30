# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# The cut's contract with git: what it asks the checkout, what it writes
# in source, and which commands make the cut and publish it — each an
# interaction on a git double that answers as a checkout would. The
# version files are real files in a temp root. Two tests run against a
# real checkout with a bare origin: the whole cut, and the notes, whose
# order and merge filtering are git's.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ReleaseCutTest < Minitest::Test
  include SorbetHelper

  CUT = Dev::Lifecycle::ReleaseCut
  TAG = Dev::Lifecycle::ReleaseTag
  GIT = Dev::Lifecycle::Git
  HEAD = "c0ffee0123456789abcdef0123456789abcdef01"
  PREVIOUS = "deadbeef0123456789abcdef0123456789abcdef"
  V120 = TAG.new("1.2.0")
  STATUS = ["status", "--porcelain"].freeze
  TAGS_V120 = ["rev-parse", "--verify", "--quiet", "refs/tags/v1.2.0"].freeze
  SHA_V120 = ["rev-parse", "--verify", "v1.2.0^{commit}"].freeze
  ADD_VERSION = ["add", "--", "VERSION"].freeze
  COMMIT_BUMP = ["commit", "-q", "-m", "Bump version to 1.2.0"].freeze
  TAG_V120 = ["tag", "v1.2.0"].freeze
  PUSH_MAIN = ["push", "-q", "origin", "main"].freeze
  PUSH_V120 = ["push", "-q", "origin", "refs/tags/v1.2.0"].freeze

  def setup
    @root = Pathname(Dir.mktmpdir("release-cut-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # A git double answering as a clean checkout of +branch+ at HEAD would:
  # +tags+ (name → sha) exist, +previous+ is what describe finds, the
  # +commits+ are the log since it, and origin/<branch> as last fetched is
  # +behind+/+ahead+ of HEAD (nil: never fetched). The mutations — add,
  # commit, tag, push — have no answer here: a test states those it
  # expects as interactions.
  def checkout(branch: "main", status: "", tags: {}, previous: nil, commits: [], behind: 0, ahead: 0)
    git = typed_mock(GIT)
    git.stubs(:root).returns(@root)
    git.stubs(:succeeds?).with(CUT::HEAD_EXISTS).returns(true)
    git.stubs(:capture).with(STATUS).returns(status)
    git.stubs(:capture).with(["branch", "--show-current"]).returns("#{branch}\n")
    git.stubs(:capture).with(["rev-parse", "HEAD"]).returns("#{HEAD}\n")
    git.stubs(:succeeds?).with { |argv| argv.first(3) == ["rev-parse", "--verify", "--quiet"] && argv.last.start_with?("refs/tags/") }.returns(false)
    tags.each do |name, sha|
      git.stubs(:succeeds?).with(["rev-parse", "--verify", "--quiet", "refs/tags/#{name}"]).returns(true)
      git.stubs(:capture).with(["rev-parse", "--verify", "#{name}^{commit}"]).returns("#{sha}\n")
    end
    git.stubs(:succeeds?).with { |argv| argv.first == "describe" }.returns(!previous.nil?)
    git.stubs(:capture).with { |argv| argv.first == "describe" }.returns("#{previous}\n")
    git.stubs(:capture).with { |argv| argv.first == "log" }.returns(commits.map { |line| "#{line}\n" }.join)
    git.stubs(:succeeds?).with(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}"]).returns(!ahead.nil?)
    git.stubs(:capture).with(["rev-list", "--left-right", "--count", "origin/#{branch}...HEAD"]).returns("#{behind}\t#{ahead}\n")
    git
  end

  def version(declared)
    (@root / "VERSION").write("#{declared}\n")
  end

  def plan(tag: V120, resuming: false, bump: CUT::VersionBump.new(from: "1.1.0", to: "1.2.0"), previous: nil, commits: [], ahead: 0, behind: 0)
    CUT::Plan.new(tag:, branch: "main", sha: HEAD, resuming:, bump:, previous:, commits:, drift: CUT::Drift.new(upstream: "origin/main", ahead:, behind:))
  end

  test "the plan of a fresh cut reads the checkout and moves nothing: the branch, HEAD, the bump from the version in source, the previous tag, the commits since, the drift" do
    Given "VERSION behind the release, a previous tag with one commit since, that commit unpushed"
    version("1.1.0")
    git = checkout(tags: { "v1.1.0" => PREVIOUS }, previous: "v1.1.0", commits: ["abc1234 add b"], ahead: 1)

    When
    read = CUT.new(git:).plan(V120)

    Then "asked whether v1.2.0 is cut and which tag precedes it, with the release's own excluded; told what the notes span and the drift"
    1 * git.succeeds?(TAGS_V120) >> false
    1 * git.succeeds?(["describe", "--tags", "--abbrev=0", "--exclude", "v1.2.0", "HEAD"]) >> true
    1 * git.capture(["log", "--oneline", "--no-merges", "--topo-order", "v1.1.0..HEAD"]) >> "abc1234 add b\n"
    1 * git.capture(["rev-list", "--left-right", "--count", "origin/main...HEAD"]) >> "0\t1\n"
    read == plan(previous: "v1.1.0", commits: ["abc1234 add b"], ahead: 1)
    read.notes == "abc1234 add b"
  end

  test "bump! writes the version into source — VERSION, and a Gemfile.lock mirroring it — and commits those files" do
    Given "a lock recording the gem at the version in source"
    version("1.1.0")
    (@root / "Gemfile.lock").write("PATH\n  remote: .\n  specs:\n    dev (1.1.0)\n      cli-ui (~> 2.0)\n\nGEM\n  specs:\n    cli-ui (2.7.0)\n")
    git = checkout

    When
    CUT.new(git:).bump!(plan)
    lock = (@root / "Gemfile.lock").read

    Then
    1 * git.capture(["add", "--", "VERSION", "Gemfile.lock"]) >> ""
    1 * git.capture(COMMIT_BUMP) >> ""
    (@root / "VERSION").read == "1.2.0\n"
    lock.include?("    dev (1.2.0)\n")
    !lock.include?("1.1.0")
  end

  test "a lock that does not mirror the version is left out of the bump: VERSION alone is committed" do
    Given
    version("1.1.0")
    (@root / "Gemfile.lock").write("GEM\n  specs:\n    cli-ui (2.7.0)\n")
    git = checkout

    When
    CUT.new(git:).bump!(plan)

    Then
    1 * git.capture(ADD_VERSION) >> ""
    1 * git.capture(COMMIT_BUMP) >> ""
    (@root / "Gemfile.lock").read == "GEM\n  specs:\n    cli-ui (2.7.0)\n"
  end

  test "tag! tags HEAD with the release's tag, and nothing else" do
    Given
    git = checkout

    When
    CUT.new(git:).tag!(plan)

    Then
    1 * git.capture(TAG_V120) >> ""
    0 * git.capture(COMMIT_BUMP)
  end

  test "cut! is the two steps in order: the bump's add and commit, then the tag" do
    Given
    version("1.1.0")
    git = checkout

    When
    CUT.new(git:).cut!(plan)

    Then
    1 * git.capture(ADD_VERSION) >> ""
    1 * git.capture(COMMIT_BUMP) >> ""
    1 * git.capture(TAG_V120) >> ""
    (@root / "VERSION").read == "1.2.0\n"
  end

  test "push! publishes the branch, then the tag, to origin" do
    Given
    git = checkout

    When
    CUT.new(git:).push!(plan)

    Then
    1 * git.capture(PUSH_MAIN) >> ""
    1 * git.capture(PUSH_V120) >> ""
  end

  test "a project without a VERSION file is tagged as it is: no bump, no commit, stock notes for a first release" do
    Given "no VERSION in the root, no tag in the history"
    git = checkout

    When
    cut = CUT.new(git:)
    read = cut.plan(TAG.new("0.1.0"))
    cut.cut!(read)

    Then "the tag alone"
    1 * git.capture(["tag", "v0.1.0"]) >> ""
    0 * git.capture(["add", "--", "VERSION"])
    read == plan(tag: TAG.new("0.1.0"), bump: nil)
    read.notes == "Release v0.1.0."
    !(@root / "VERSION").exist?
  end

  test "a VERSION already at the release's version needs no bump: HEAD is tagged as it is" do
    Given
    version("1.2.0")
    git = checkout

    When
    cut = CUT.new(git:)
    read = cut.plan(V120)
    cut.cut!(read)

    Then
    1 * git.capture(TAG_V120) >> ""
    0 * git.capture(COMMIT_BUMP)
    read.bump.nil?
    !read.resuming
    (@root / "VERSION").read == "1.2.0\n"
  end

  test "a run whose cut landed resumes: the tag on HEAD makes the plan say so, cut! moves nothing, push! replays idempotently" do
    Given "VERSION at the release, its tag on HEAD"
    version("1.2.0")
    git = checkout(tags: { "v1.2.0" => HEAD })

    When
    cut = CUT.new(git:)
    read = cut.plan(V120)
    cut.cut!(read)
    cut.push!(read)
    cut.push!(read)

    Then "the two pushes, each twice; no add, commit or tag"
    2 * git.capture(PUSH_MAIN) >> ""
    2 * git.capture(PUSH_V120) >> ""
    0 * git.capture(TAG_V120)
    0 * git.capture(COMMIT_BUMP)
    read == plan(resuming: true, bump: nil)
    (@root / "VERSION").read == "1.2.0\n"
  end

  test "the plan's base is the checkout as it stands, with its drift from the remote-tracking ref as last fetched — never a fetch (dev#514): #{what}" do
    Given "origin/main as last fetched #{what}"
    git = checkout(ahead:, behind:)

    When
    read = CUT.new(git:).plan(V120)

    Then "rev-list over the symmetric difference, its left the remote's commits; nothing fetched or pulled"
    1 * git.capture(["rev-list", "--left-right", "--count", "origin/main...HEAD"]) >> "#{behind}\t#{ahead}\n"
    0 * git.capture(["fetch", "-q", "origin"])
    read.sha == HEAD
    read.drift == CUT::Drift.new(upstream: "origin/main", ahead:, behind:)
    read.drift.to_s == described

    Where
    what                                | ahead | behind | described
    "in sync"                           | 0     | 0      | "in sync with origin/main"
    "one commit unpushed"               | 1     | 0      | "1 ahead of origin/main, unpushed"
    "two commits behind the last fetch" | 0     | 2      | "2 behind origin/main as last fetched"
    "diverged"                          | 1     | 1      | "1 ahead, 1 behind origin/main as last fetched"
  end

  test "a branch origin was never fetched for has no drift to read: the base says so (dev#514)" do
    Given "no refs/remotes/origin/1.x"
    git = checkout(branch: "1.x", ahead: nil, behind: nil)

    When
    read = CUT.new(git:).plan(TAG.new("1.2.1"))

    Then
    1 * git.succeeds?(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/1.x"]) >> false
    0 * git.capture(["rev-list", "--left-right", "--count", "origin/1.x...HEAD"])
    read.branch == "1.x"
    read.drift == CUT::Drift.new(upstream: "origin/1.x", ahead: nil, behind: nil)
    read.drift.to_s == "origin/1.x never fetched"
  end

  test "sha is the commit the tag points at, verified" do
    Given
    git = checkout(tags: { "v1.2.0" => PREVIOUS })

    When
    sha = CUT.new(git:).sha(V120)

    Then
    1 * git.capture(SHA_V120) >> "#{PREVIOUS}\n"
    sha == PREVIOUS
  end

  test "cut_at_head? is the resume question alone: true for the tag on HEAD, false for no tag or a tag on an ancestor — never a refusal (dev#901): #{what}" do
    Given
    git = checkout(tags:)

    Expect
    CUT.new(git:).cut_at_head?(V120) == answer

    Where
    what                     | tags                     | answer
    "the tag on HEAD"        | { "v1.2.0" => HEAD }     | true
    "the tag on an ancestor" | { "v1.2.0" => PREVIOUS } | false
    "no such tag"            | {}                       | false
  end

  test "a tag that exists on another commit is refused: that version is cut" do
    Given
    git = checkout(tags: { "v1.2.0" => PREVIOUS })

    When
    CUT.new(git:).plan(V120)

    Then
    error = raises(CUT::TagElsewhereError)
    error.message.include?("v1.2.0 already tags #{PREVIOUS[0, 12]}, not HEAD (#{HEAD[0, 12]})")
  end

  test "a dirty tree is refused before anything, with git's status" do
    Given
    git = checkout(status: " M a.txt\n?? wip.txt\n")

    When
    CUT.new(git:).plan(V120)

    Then "status was the one question after the checkout's existence; nothing else asked"
    1 * git.capture(STATUS) >> " M a.txt\n?? wip.txt\n"
    0 * git.capture(["branch", "--show-current"])
    error = raises(CUT::DirtyTreeError)
    error.message.end_with?("a release is cut from what is committed:\nM a.txt\n?? wip.txt")
  end

  test "a detached HEAD is refused: there is no branch to publish" do
    Given
    git = checkout(branch: "")

    When
    CUT.new(git:).plan(V120)

    Then
    raises(CUT::DetachedHeadError)
  end

  test "a directory that is not a checkout with a commit is refused, before its status is asked" do
    Given
    git = checkout

    When
    CUT.new(git:).plan(V120)

    Then
    1 * git.succeeds?(CUT::HEAD_EXISTS) >> false
    0 * git.capture(STATUS)
    error = raises(CUT::NotACheckoutError)
    error.message == "#{@root} is not a git checkout with a commit — a release is cut from one"
  end

  test "a push the remote refuses is git's own failure, and the tag is not pushed after it" do
    Given
    git = checkout
    refusal = GIT::CommandFailedError.new("git push -q origin main failed: no")

    When
    CUT.new(git:).push!(plan)

    Then
    1 * git.capture(PUSH_MAIN) >> raises(refusal)
    0 * git.capture(PUSH_V120)
    raises(GIT::CommandFailedError)
  end

  # --- against a real checkout ---------------------------------------------

  # A checkout with one commit, pushed to a bare origin beside it.
  def real_checkout
    @origin = @root / "origin.git"
    checkout = @root / "checkout"
    GIT.new(root: @root).capture(["init", "-q", "--bare", @origin.to_s])
    checkout.mkpath
    git = GIT.new(root: checkout)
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

  def remote_refs
    GIT.new(root: @origin).capture(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/", "refs/tags/"])
      .lines.to_h { |line| line.strip.split(" ", 2) }
  end

  # A commit stamped at +seconds+ past the epoch, so a test can arrange
  # the date order git logs by default.
  def commit_at(git, message, seconds)
    git.capture(["commit", "-q", "--allow-empty", "-m", message], env: { "GIT_COMMITTER_DATE" => "@#{seconds} +0000" })
  end

  test "against a real checkout, a project with a VERSION file: the plan bumps it; cut! commits the bump and tags; push! publishes branch and tag" do
    Given "the version in source behind the release, and a previous tag with one commit since"
    git = real_checkout
    root = git.root
    (root / "VERSION").write("1.1.0\n")
    git.capture(["add", "VERSION"])
    git.capture(["commit", "-q", "-m", "version 1.1.0"])
    git.capture(["tag", "v1.1.0"])
    git.capture(["push", "-q", "origin", "main", "refs/tags/v1.1.0"])
    previous = git.capture(["rev-parse", "HEAD"]).strip
    (root / "b.txt").write("b\n")
    git.capture(["add", "b.txt"])
    git.capture(["commit", "-q", "-m", "add b"])
    before = git.capture(["rev-parse", "HEAD"]).strip
    cut = CUT.new(git:)

    When
    read = cut.plan(V120)
    cut.cut!(read)
    cut.push!(read)
    head = git.capture(["rev-parse", "HEAD"]).strip

    Then "the plan read the branch, the bump and the notes before anything moved; " \
         "one bump commit on top of the branch, tagged, both on origin; the tag's commit is what sha answers, and the cut is on HEAD"
    read == CUT::Plan.new(
      tag: V120, branch: "main", sha: before, resuming: false,
      bump: CUT::VersionBump.new(from: "1.1.0", to: "1.2.0"),
      previous: "v1.1.0", commits: ["#{before[0, 7]} add b"], drift: CUT::Drift.new(upstream: "origin/main", ahead: 1, behind: 0),
    )
    (root / "VERSION").read == "1.2.0\n"
    git.capture(["log", "-1", "--format=%s"]).strip == "Bump version to 1.2.0"
    head != before
    git.capture(["rev-parse", "v1.2.0^{commit}"]).strip == head
    cut.sha(V120) == head
    cut.cut_at_head?(V120)
    !cut.cut_at_head?(TAG.new("1.1.0"))
    git.capture(["status", "--porcelain"]).empty?
    remote_refs == { "refs/heads/main" => head, "refs/tags/v1.2.0" => head, "refs/tags/v1.1.0" => previous }
  end

  test "against a real checkout, the notes are the changes themselves: merge commits are left out, and a merged branch's commits stay together; a dirty tree is refused with git's status" do
    Given "a previous tag, then a branch of two commits merged into main around a commit of main's own, " \
          "committed in an order that interleaves them by date"
    git = real_checkout
    git.capture(["tag", "v1.1.0"])
    git.capture(["checkout", "-q", "-b", "feature"])
    commit_at(git, "feature a", 1)
    git.capture(["checkout", "-q", "main"])
    commit_at(git, "main side", 2)
    git.capture(["checkout", "-q", "feature"])
    commit_at(git, "feature b", 3)
    git.capture(["checkout", "-q", "main"])
    git.capture(["merge", "-q", "--no-ff", "-m", "Merge branch 'feature'", "feature"], env: { "GIT_COMMITTER_DATE" => "@4 +0000" })
    subjects = ->(commits) { commits.map { |line| line.split(" ", 2).last } }

    When
    read = CUT.new(git:).plan(V120)
    (git.root / "a.txt").write("changed\n")
    dirty = begin
      CUT.new(git:).plan(V120)
    rescue CUT::DirtyTreeError => e
      e
    end

    Then "no merge line; the branch's two commits are adjacent; the dirty tree named in the refusal"
    subjects.call(read.commits) == ["feature b", "feature a", "main side"]
    read.commits.all? { |line| line.match?(/\A\h{7} /) }
    read.previous == "v1.1.0"
    dirty.message.include?("M a.txt")
  end
end

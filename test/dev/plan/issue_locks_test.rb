# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/child_lock_holder"

# The per-issue locks against real lock files: one held from a child
# process, so the sweep meets a lock it cannot take and a hold meets one
# it must wait for.
transform!(RSpock::AST::Transformation)
class Dev::Plan::IssueLocksTest < Minitest::Test
  REPO = "d3mlabs/demo"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  test "path names the lock by owner, repo and number under the dir; acquire takes it non-blocking and answers nil while another process holds it" do
    Given
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "locks")
    FileUtils.mkdir_p(locks.dir)
    holder = ChildLockHolder.new(locks.path(ref("other/held#4"))).hold

    When
    taken = locks.acquire(ref("demo#7"))
    refused = locks.acquire(ref("other/held#4"))

    Then
    locks.path(ref("demo#7")) == Pathname(dir) / "locks" / "d3mlabs--demo--7.lock"
    taken.is_a?(File)
    Pathname(taken.path) == locks.path(ref("demo#7"))
    refused.nil?

    Cleanup
    taken&.close
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "the node locks, the tick locks and the repository locks are three dirs under the state home (plans#139, dev#1368)" do
    Expect
    Dev::Plan::IssueLocks.nodes_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-locks")
    Dev::Plan::IssueLocks.ticks_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-ticks")
    Dev::Plan::IssueLocks.repos_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-repos")
  end

  test "hold takes a free lock at once, runs the block under it, answers what the block answered and lets the lock go after — saying nothing (plans#139)" do
    Given
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "ticks")
    told = []
    held_inside = nil

    When
    answer = locks.hold(ref("demo#12"), waiting: ->(path) { told << path }) do
      held_inside = locks.acquire(ref("demo#12")).nil?
      :passed
    end
    free_after = locks.acquire(ref("demo#12"))

    Then "the block ran under the lock — a second take inside refused — and the lock is free once it ends"
    answer == :passed
    held_inside
    free_after.is_a?(File)
    told == []

    Cleanup
    free_after&.close
    FileUtils.rm_rf(dir)
  end

  test "hold on a lock another process holds tells the waiting proc the path once and runs the block when that process lets go (plans#139)" do
    Given "a child holding the plan's tick lock"
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "ticks")
    FileUtils.mkdir_p(locks.dir)
    holder = ChildLockHolder.new(locks.path(ref("demo#12"))).hold
    told = []
    # The holder is released from the waiting report itself: the report
    # runs before the blocking take, so the hold proceeds only once the
    # child is gone.
    waiting = lambda do |path|
      told << path
      holder.release
    end

    When
    answer = locks.hold(ref("demo#12"), waiting: waiting) { :passed_after_wait }

    Then
    answer == :passed_after_wait
    told == [locks.path(ref("demo#12"))]

    Cleanup
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "hold waiting on a file a sweep replaces under it lets the stale inode's lock go and holds the path's: the block runs under the lock the next holder contends" do
    Given "a child holding the lock; once the waiter has the old file open, the file is removed and made anew — a sweep's effect — and the child let go"
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "ticks")
    FileUtils.mkdir_p(locks.dir)
    path = locks.path(ref("demo#12"))
    holder = ChildLockHolder.new(path).hold
    replaced = nil
    # The waiting report runs before the waiter opens the file, so the
    # replacement waits on a thread for the open — one more descriptor
    # in this process — and only then swaps the file and frees the child.
    waiting = lambda do |_path|
      descriptors_before = Dir.children("/dev/fd").size
      replaced = Thread.new do
        sleep(0.01) until Dir.children("/dev/fd").size > descriptors_before
        FileUtils.rm_f(path)
        FileUtils.touch(path)
        holder.release
      end
    end

    When
    contended_inside = locks.hold(ref("demo#12"), waiting: waiting) { locks.acquire(ref("demo#12")).nil? }
    replaced.join

    Then "the take inside refused: the hold was on the path's file, not the removed one"
    contended_inside

    Cleanup
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "hold lets the lock go when the block raises" do
    Given
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "ticks")

    When
    raised = begin
      locks.hold(ref("demo#12")) { raise ArgumentError, "the pass failed" }
    rescue ArgumentError => e
      e
    end
    free_after = locks.acquire(ref("demo#12"))

    Then
    raised.message == "the pass failed"
    free_after.is_a?(File)

    Cleanup
    free_after&.close
    FileUtils.rm_rf(dir)
  end

  test "prune removes every lock file no process holds and keeps one a child process holds; a file that is no lock, and a missing dir, are left alone (dev#1196)" do
    Given "two released locks, one held from a child, a stray file"
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "locks")
    locks.acquire(ref("demo#7")).close
    locks.acquire(ref("other/repo#9")).close
    holder = ChildLockHolder.new(locks.path(ref("demo#8"))).hold
    (locks.dir / "notes.txt").write("not a lock\n")

    When "swept while the child holds its lock, then again once it is gone"
    removed = locks.prune
    holder.release
    after_release = locks.prune

    Then "the released two go, the held one stays until its holder ends; the stray file is nobody's"
    removed.sort == [locks.path(ref("demo#7")), locks.path(ref("other/repo#9"))].sort
    after_release == [locks.path(ref("demo#8"))]
    locks.dir.children.map { |path| path.basename.to_s } == ["notes.txt"]
    Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "absent").prune == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "keep_inherited marks the lock descriptor the environment names close-on-exec, so a pass's own children do not carry its lock; no name, or no such descriptor, and nothing is done (dev#1222)" do
    Given "a lock held here whose descriptor a driver would hand the pass"
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "locks")
    lock = locks.acquire(ref("demo#7"))
    lock.close_on_exec = false

    When
    kept = Dev::Plan::IssueLocks.keep_inherited(env: { Dev::Plan::IssueLocks::FD_ENV => lock.fileno.to_s })
    unnamed = Dev::Plan::IssueLocks.keep_inherited(env: {})
    absent = Dev::Plan::IssueLocks.keep_inherited(env: { Dev::Plan::IssueLocks::FD_ENV => "4095" })

    Then "the named descriptor is kept by this process and closed on exec; the lock is still held"
    kept
    lock.close_on_exec?
    !lock.closed?
    !unnamed
    !absent

    Cleanup
    lock.close
    FileUtils.rm_rf(dir)
  end
end

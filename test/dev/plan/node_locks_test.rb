# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/child_lock_holder"

# The per-node locks against real lock files: one held from a child
# process, so the sweep meets a lock it cannot take.
transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeLocksTest < Minitest::Test
  REPO = "d3mlabs/demo"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  test "path names the lock by owner, repo and number under the dir; acquire takes it non-blocking and answers nil while another process holds it" do
    Given
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "locks")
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

  test "prune removes every lock file no process holds and keeps one a child process holds; a file that is no lock, and a missing dir, are left alone (dev#1196)" do
    Given "two released locks, one held from a child, a stray file"
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "locks")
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
    Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "absent").prune == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "keep_inherited marks the lock descriptor the environment names close-on-exec, so a pass's own children do not carry its lock; no name, or no such descriptor, and nothing is done (dev#1222)" do
    Given "a lock held here whose descriptor a driver would hand the pass"
    dir = Dir.mktmpdir("dev-plan-locks-")
    locks = Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "locks")
    lock = locks.acquire(ref("demo#7"))
    lock.close_on_exec = false

    When
    kept = Dev::Plan::NodeLocks.keep_inherited(env: { Dev::Plan::NodeLocks::FD_ENV => lock.fileno.to_s })
    unnamed = Dev::Plan::NodeLocks.keep_inherited(env: {})
    absent = Dev::Plan::NodeLocks.keep_inherited(env: { Dev::Plan::NodeLocks::FD_ENV => "4095" })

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

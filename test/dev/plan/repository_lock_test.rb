# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/child_lock_holder"

# The lock on one checkout's shared `.git` (dev#1368), against real lock
# files: one held from a child process, so a hold meets one it must wait
# for and says so.
transform!(RSpock::AST::Transformation)
class Dev::Plan::RepositoryLockTest < Minitest::Test
  REPO = "d3mlabs/demo"

  test "path names the lock by owner and repo under the dir; hold runs the block under it, answers what it answered and lets it go after" do
    Given
    dir = Dir.mktmpdir("dev-plan-repo-lock-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "repos")
    told = []
    lock = Dev::Plan::RepositoryLock.new(locks: locks, owner_repo: REPO, waiting: ->(path) { told << path })
    held_inside = nil

    When
    answer = lock.hold do
      held_inside = locks.take("d3mlabs--demo").nil?
      :fetched
    end
    free_after = locks.take("d3mlabs--demo")

    Then
    lock.owner_repo == REPO
    lock.path == Pathname(dir) / "repos" / "d3mlabs--demo.lock"
    answer == :fetched
    held_inside
    free_after.is_a?(File)
    told == []

    Cleanup
    free_after&.close
    FileUtils.rm_rf(dir)
  end

  test "hold while another pass holds the checkout's lock tells the waiting proc the path once and runs the block once that pass lets go; a lock without a waiting proc says nothing" do
    Given "a child holding the lock, as another pass mid-fetch would; the report lets it go, as that fetch ending would"
    dir = Dir.mktmpdir("dev-plan-repo-lock-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "repos")
    FileUtils.mkdir_p(locks.dir)
    holder = ChildLockHolder.new(locks.path("d3mlabs--demo")).hold
    told = []
    waiting = lambda do |path|
      told << path
      holder.release
    end
    lock = Dev::Plan::RepositoryLock.new(locks: locks, owner_repo: REPO, waiting: waiting)
    silent = Dev::Plan::RepositoryLock.new(locks: locks, owner_repo: REPO)

    When
    answer = lock.hold { :fetched_after_wait }
    silent_answer = silent.hold { :fetched_at_once }

    Then
    answer == :fetched_after_wait
    silent_answer == :fetched_at_once
    told == [lock.path]

    Cleanup
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "hold lets the lock go when the block raises" do
    Given
    dir = Dir.mktmpdir("dev-plan-repo-lock-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "repos")
    lock = Dev::Plan::RepositoryLock.new(locks: locks, owner_repo: REPO)

    When
    raised = begin
      lock.hold { raise Dev::Lifecycle::Git::CommandFailedError, "git fetch failed" }
    rescue Dev::Lifecycle::Git::CommandFailedError => e
      e
    end
    free_after = locks.take("d3mlabs--demo")

    Then
    raised.message == "git fetch failed"
    free_after.is_a?(File)

    Cleanup
    free_after&.close
    FileUtils.rm_rf(dir)
  end
end

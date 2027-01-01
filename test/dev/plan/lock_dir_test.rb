# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/child_lock_holder"

# The lock directory's mechanics by name, against real lock files; the
# waits, the sweep under a wait and the prune's refusal of a held file
# are pinned through `IssueLocks` in its own test, the one keyed view
# that predates this one.
transform!(RSpock::AST::Transformation)
class Dev::Plan::LockDirTest < Minitest::Test
  test "path names the lock under the dir with the suffix; take creates the dir and the file, holds it non-blocking, and answers nil while another process holds it" do
    Given
    dir = Dir.mktmpdir("dev-plan-lock-dir-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "locks")
    FileUtils.mkdir_p(locks.dir)
    holder = ChildLockHolder.new(locks.path("held")).hold

    When
    taken = locks.take("free")
    refused = locks.take("held")

    Then
    locks.path("free") == Pathname(dir) / "locks" / "free.lock"
    taken.is_a?(File)
    Pathname(taken.path) == locks.path("free")
    refused.nil?

    Cleanup
    taken&.close
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "hold runs the block under the named lock, answers what it answered, says nothing when the lock was free and lets it go after" do
    Given
    dir = Dir.mktmpdir("dev-plan-lock-dir-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "locks")
    told = []
    held_inside = nil

    When
    answer = locks.hold("repo", waiting: ->(path) { told << path }) do
      held_inside = locks.take("repo").nil?
      :passed
    end
    free_after = locks.take("repo")

    Then
    answer == :passed
    held_inside
    free_after.is_a?(File)
    told == []

    Cleanup
    free_after&.close
    FileUtils.rm_rf(dir)
  end

  test "hold on a lock another process holds tells the waiting proc the path once and runs the block once that process lets go" do
    Given "a child holding the lock, released from the waiting report"
    dir = Dir.mktmpdir("dev-plan-lock-dir-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "locks")
    FileUtils.mkdir_p(locks.dir)
    holder = ChildLockHolder.new(locks.path("repo")).hold
    told = []
    waiting = lambda do |path|
      told << path
      holder.release
    end

    When
    answer = locks.hold("repo", waiting: waiting) { :passed_after_wait }

    Then
    answer == :passed_after_wait
    told == [locks.path("repo")]

    Cleanup
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "prune removes the released lock files and keeps one a child holds; a missing dir prunes nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-lock-dir-")
    locks = Dev::Plan::LockDir.new(dir: Pathname(dir) / "locks")
    locks.take("released").close
    holder = ChildLockHolder.new(locks.path("held")).hold

    When
    removed = locks.prune

    Then
    removed == [locks.path("released")]
    locks.dir.children == [locks.path("held")]
    Dev::Plan::LockDir.new(dir: Pathname(dir) / "absent").prune == []

    Cleanup
    holder.release
    FileUtils.rm_rf(dir)
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/locker"
require "dev/deps/lockfile"

transform!(RSpock::AST::Transformation)
class Dev::Deps::LockerTest < Minitest::Test
  test "base class lock raises NotImplementedError" do
    When "asking the abstract locker to solve a declaration set"
    Dev::Deps::Locker.new.lock([], floating: [], lockfile: Dev::Deps::Lockfile::EMPTY)

    Then
    raises NotImplementedError
  end

  test "a locker whose files are the lock's alone has nothing of its own to go stale: the base answer is no file (dev#941)" do
    Expect
    Dev::Deps::Locker.new.stale([]) == []
  end
end

# typed: false
# frozen_string_literal: true

require "support/captured_status"

# Real Process::Status values for the classes that read one. A shell
# adapter's `success?` / `exitstatus` branch is the behaviour under test,
# so the status is a real one, not a double answering `success?`. Ruby has
# no constructor for Process::Status; the one way to a value is a child
# that exited with the code, captured once per code for the run
# (CapturedStatus) — a status is a value, and one child per ask was a
# spawn per mocked command across the suite (dev#1271).
module ExitStatuses
  # @param code [Integer] the exit code the status reports
  # @return [Process::Status]
  def exit_status(code)
    CapturedStatus.of(Integer(code))
  end
end

# typed: false
# frozen_string_literal: true

# Real Process::Status values for the classes that read one. A shell
# adapter's `success?` / `exitstatus` branch is the behaviour under test,
# so the status is a real one, not a double answering `success?`. Ruby has
# no constructor for Process::Status; the one way to a value is a child
# that exited with the code, so the helper runs the cheapest one — once
# per code: a status is immutable, and every test asking for the same
# code gets the same one.
module ExitStatuses
  # @param code [Integer] the exit code the status reports
  # @return [Process::Status]
  def exit_status(code)
    ExitStatuses.statuses[Integer(code)] ||= begin
      _pid, status = Process.wait2(Process.spawn("sh", "-c", "exit #{Integer(code)}"))
      status
    end
  end

  class << self
    # @return [Hash{Integer => Process::Status}] the statuses made so far, by code
    def statuses
      @statuses ||= {}
    end
  end
end

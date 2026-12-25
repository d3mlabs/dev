# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/slot_service"
require "dev/runner_setup"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::SlotServiceTest < Minitest::Test
  # The process boundary: records each `system` and answers as told.
  class RecordingExecutor < Dev::RunnerSetup::Executor
    attr_reader :calls

    def initialize(ok: true)
      super()
      @ok = ok
      @calls = []
    end

    def system(*argv, chdir: nil)
      @calls << [argv, chdir]
      @ok
    end
  end

  test "stop and start run svc.sh in the slot's dir, with sudo on Linux and bare on a Mac: #{platform}" do
    Given
    executor = RecordingExecutor.new
    service = Dev::Fleet::SlotService.new(executor: executor, host_platform: platform)

    When
    service.stop("/home/runner/actions-runner-agent")
    service.start("/home/runner/actions-runner-agent")

    Then
    executor.calls == [
      [prefix + ["./svc.sh", "stop"], "/home/runner/actions-runner-agent"],
      [prefix + ["./svc.sh", "start"], "/home/runner/actions-runner-agent"],
    ]

    Where
    platform      | prefix
    "linux-x64"   | ["sudo"]
    "osx-arm64"   | []
  end

  test "a svc.sh that refuses is a ServiceError naming the action and the dir" do
    Given
    service = Dev::Fleet::SlotService.new(executor: RecordingExecutor.new(ok: false), host_platform: "linux-x64")

    When
    service.stop("/home/runner/actions-runner-agent")

    Then
    e = raises(Dev::Fleet::SlotService::ServiceError)
    e.message == "svc.sh stop failed in /home/runner/actions-runner-agent"
  end
end

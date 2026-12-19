# typed: strict
# frozen_string_literal: true

require "dev/runner_setup"

module Dev
  module Fleet
    # One slot's runner service, stopped and started in its dir — the
    # window `dev runner apply` closes around an act on a drained slot,
    # so no job lands between the busy read and the verb. The same
    # `svc.sh` and the same OS split as the enrollment's own install and
    # teardown (RunnerSetup.service_argv); the process boundary is
    # injectable, and tests bind a fake that records the calls.
    class SlotService
      extend T::Sig

      # svc.sh refused the action; the slot is left as it was.
      class ServiceError < RuntimeError; end

      STOP = "stop"
      START = "start"

      # @param executor [#system] the command boundary (svc.sh owns the terminal)
      # @param host_platform [String] actions-runner platform slug; drives the svc.sh sudo split
      sig { params(executor: T.untyped, host_platform: String).void }
      def initialize(executor: RunnerSetup::Executor.new, host_platform: RunnerSetup.detect_host_platform)
        @exec = executor
        @host_platform = host_platform
      end

      # @param dir [String] the slot's dir
      # @return [void]
      # @raise [ServiceError]
      sig { params(dir: String).void }
      def stop(dir)
        run(STOP, dir)
      end

      # @param dir [String] the slot's dir
      # @return [void]
      # @raise [ServiceError]
      sig { params(dir: String).void }
      def start(dir)
        run(START, dir)
      end

      private

      # @param action [String] a svc.sh subcommand
      # @param dir [String]
      # @return [void]
      # @raise [ServiceError]
      sig { params(action: String, dir: String).void }
      def run(action, dir)
        argv = RunnerSetup.service_argv(action, host_platform: @host_platform)
        return if @exec.system(*argv, chdir: dir)

        raise ServiceError, "svc.sh #{action} failed in #{dir}"
      end
    end
  end
end

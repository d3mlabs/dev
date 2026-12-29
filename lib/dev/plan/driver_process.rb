# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "build_record"
require_relative "drivers"

module Dev
  module Plan
    # A local driver as a process of its own (dev#1161): `dev plan
    # build-driver`, started by the watcher `build --local` becomes in a
    # process group the driver leads, its stdin the null device and its
    # stdout and stderr the record's `driver.log` — so the terminal's
    # Ctrl-C and hangup reach the watcher alone, and the watcher gone
    # (`q`, a closed terminal, a kill) costs the driver nothing. What the
    # watcher holds of it: the pid, where its output goes, whether and
    # how it ended; and the one way anything stops a driver — the
    # interrupt, sent to the group it leads. The class is the `Drivers`
    # role's implementation: what the accessor starts drivers through.
    class DriverProcess
      extend T::Sig
      extend Drivers

      # The signal a stop is: Ctrl-C, as the terminal would send it.
      STOP_SIGNAL = "INT"

      sig { returns(Integer) }
      attr_reader :pid

      # @return [Pathname] `driver.log`, where the driver's output goes
      sig { returns(Pathname) }
      attr_reader :log_path

      class << self
        extend T::Sig

        # Start the driver: its record directory made, its log opened
        # fresh, the process spawned into a group of its own.
        #
        # @param argv [Array<String>] the whole command line, `dev plan build-driver …`
        # @param env [Hash{String => String, nil}] what the child's environment gets on top of this process's
        # @param dir [Pathname] the record's directory, named by the dispatch id
        # @param chdir [Pathname] where the driver runs: the checkout
        # @return [DriverProcess]
        sig { override.params(argv: T::Array[String], env: T::Hash[String, T.nilable(String)], dir: Pathname, chdir: Pathname).returns(DriverProcess) }
        def start(argv:, env:, dir:, chdir:)
          FileUtils.mkdir_p(dir)
          log_path = dir / BuildRecord::DRIVER_LOG_FILE
          pid = File.open(log_path, File::WRONLY | File::CREAT | File::TRUNC, 0o644) do |log|
            T.unsafe(Process).spawn(env, *argv, pgroup: true, in: File::NULL, [:out, :err] => log, chdir: chdir.to_s)
          end
          new(pid: pid, log_path: log_path)
        end

        # Stop a driver by pid: the interrupt to the group it leads — an
        # operator's driver, its passes with it — or to the driver alone
        # when it leads none: a sub-plan's driver is its parent's child,
        # in the parent build's group, and stopping it must not stop the
        # parent.
        #
        # @param pid [Integer] the driver's pid, as its record holds it
        # @return [void]
        # @raise [Errno::ESRCH] no such process
        # @raise [Errno::EPERM] another user's
        sig { override.params(pid: Integer).void }
        def interrupt(pid)
          Process.kill(STOP_SIGNAL, Process.getpgid(pid) == pid ? -pid : pid)
        end
      end

      # @param pid [Integer]
      # @param log_path [Pathname]
      sig { params(pid: Integer, log_path: Pathname).void }
      def initialize(pid:, log_path:)
        @pid = pid
        @log_path = log_path
        @exit_status = T.let(nil, T.nilable(Process::Status))
      end

      # Whether the driver has ended, reaping it when it has.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def exited?
        !exit_status.nil?
      end

      # @return [Process::Status, nil] how the driver ended, once it has
      sig { returns(T.nilable(Process::Status)) }
      def exit_status
        @exit_status ||= reaped(Process.wait2(@pid, Process::WNOHANG))
      end

      # Block until the driver ends.
      #
      # @return [Process::Status]
      sig { returns(Process::Status) }
      def wait
        @exit_status ||= T.must(reaped(Process.wait2(@pid)))
      end

      # Stop the driver and the passes in its group.
      #
      # @return [void]
      sig { void }
      def interrupt
        self.class.interrupt(@pid)
      rescue Errno::ESRCH
        # Already gone: its exit is what the watcher reads next.
        nil
      end

      private

      # @param waited [Array(Integer, Process::Status), nil] what `wait2` answered
      # @return [Process::Status, nil] the status, when the driver was reaped
      sig { params(waited: T.nilable([Integer, Process::Status])).returns(T.nilable(Process::Status)) }
      def reaped(waited)
        return nil if waited.nil?

        _pid, status = waited
        status
      end
    end
  end
end

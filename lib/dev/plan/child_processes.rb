# typed: strict
# frozen_string_literal: true

require "pathname"

module Dev
  module Plan
    # The passes' children as the in-process executor reaches them:
    # started with the streams and the descriptor each is handed, looked
    # at for their end, interrupted, reaped — the one place a pass
    # touches `Process`. The executor takes one as its `children:`; a
    # test hands a stand-in.
    class ChildProcesses
      extend T::Sig

      # Start a child in `chdir`, both its streams on `out`, `lock`
      # inherited as the descriptor it is in this process.
      #
      # @param env [Hash{String => String, nil}] what the child's environment gets on top of this process's; nil unsets
      # @param argv [Array<String>] the whole command line
      # @param chdir [Pathname] where the child runs
      # @param out [IO] where its stdout and stderr go
      # @param lock [File] the node's lock, held open by the child as by this process
      # @return [Integer] the child's pid
      sig { params(env: T::Hash[String, T.nilable(String)], argv: T::Array[String], chdir: Pathname, out: IO, lock: File).returns(Integer) }
      def spawn(env:, argv:, chdir:, out:, lock:)
        T.unsafe(Process).spawn(env, *argv, chdir: chdir.to_s, [:out, :err] => out, lock => lock)
      end

      # Ctrl-C to the child, as its terminal would send it.
      #
      # @param pid [Integer]
      # @return [void]
      # @raise [Errno::ESRCH] no such process
      sig { params(pid: Integer).void }
      def interrupt(pid)
        Process.kill("INT", pid)
      end

      # One look at whether the child has exited, reaping it when it has.
      #
      # @param pid [Integer]
      # @return [Process::Status, nil] how it ended; nil while it runs
      sig { params(pid: Integer).returns(T.nilable(Process::Status)) }
      def exit_status(pid)
        _pid, status = Process.wait2(pid, Process::WNOHANG)
        status
      end

      # Block until the child exits.
      #
      # @param pid [Integer]
      # @return [Process::Status] how it ended
      sig { params(pid: Integer).returns(Process::Status) }
      def wait(pid)
        _pid, status = Process.wait2(pid)
        T.must(status)
      end
    end
  end
end

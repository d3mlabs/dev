# typed: strict
# frozen_string_literal: true

require "pathname"

module Dev
  module Plan
    # One child an in-process executor runs (dev#1271): a node's pass, or a
    # sub-plan's driver, from its start to its end — what the executor
    # asks of it after starting it: whether it has ended and how, once
    # blocking for the end, and the interrupt a stop is.
    module Child
      extend T::Sig
      extend T::Helpers

      interface!

      # @return [Integer] the child's pid, what the run record names
      sig { abstract.returns(Integer) }
      def pid; end

      # Whether the child has ended, reaping it when it has.
      #
      # @return [Process::Status, nil] how it ended; nil while it runs
      sig { abstract.returns(T.nilable(Process::Status)) }
      def exit_status; end

      # Block until the child ends.
      #
      # @return [Process::Status]
      sig { abstract.returns(Process::Status) }
      def wait; end

      # Ctrl-C to the child, as its terminal would send it.
      #
      # @return [void]
      sig { abstract.void }
      def interrupt; end
    end

    # What starts the children an in-process executor runs (dev#1271),
    # as the executor needs it: the command line it decided on, the
    # environment, the checkout to run in, the log both its streams go
    # to and the node's lock it inherits as itself. `ChildProcess` is the
    # implementation — a process of this one's — and a test stands an
    # in-process fake behind the role: the executor's job is deciding what
    # to run and relaying what it writes, the adapter's is running it.
    module Children
      extend T::Sig
      extend T::Helpers

      interface!

      # @param argv [Array<String>] the whole command line, `dev plan build-node …` or `dev plan build-driver …`
      # @param env [Hash{String => String, nil}] what the child's environment gets on top of this process's
      # @param chdir [Pathname] where the child runs: the node repo's checkout, or the driver's own
      # @param log [File] the child's log, open for writing: its stdout and stderr both
      # @param lock [File] the node's lock, held; the child inherits it as the descriptor it is
      # @return [Child]
      sig { abstract.params(argv: T::Array[String], env: T::Hash[String, T.nilable(String)], chdir: Pathname, log: File, lock: File).returns(Child) }
      def start(argv:, env:, chdir:, log:, lock:); end
    end

    # The child as a process of this one (the `Children` and `Child`
    # roles' implementation): started with its streams on the log and the
    # lock's descriptor passed as itself, reaped by `wait2`, stopped by
    # the interrupt to its pid — in this process's group, so a stop of
    # the group reaches it and its driver alike.
    class ChildProcess
      extend T::Sig
      extend Children
      include Child

      # The signal a stop is: Ctrl-C, as the terminal would send it.
      STOP_SIGNAL = "INT"

      sig { override.returns(Integer) }
      attr_reader :pid

      class << self
        extend T::Sig

        sig { override.params(argv: T::Array[String], env: T::Hash[String, T.nilable(String)], chdir: Pathname, log: File, lock: File).returns(Child) }
        def start(argv:, env:, chdir:, log:, lock:)
          pid = T.unsafe(Process).spawn(env, *argv, chdir: chdir.to_s, [:out, :err] => log, lock => lock)
          new(pid: pid)
        end
      end

      # @param pid [Integer]
      sig { params(pid: Integer).void }
      def initialize(pid:)
        @pid = pid
        @exit_status = T.let(nil, T.nilable(Process::Status))
      end

      sig { override.returns(T.nilable(Process::Status)) }
      def exit_status
        @exit_status ||= reaped(Process.wait2(@pid, Process::WNOHANG))
      end

      sig { override.returns(Process::Status) }
      def wait
        @exit_status ||= T.must(reaped(Process.wait2(@pid)))
      end

      # One already dead (the operator's Ctrl-C reached the whole group
      # before the driver's stop did) still takes it: the child is this
      # process's until the reap, and a signal to an unreaped child is delivered.
      sig { override.void }
      def interrupt
        Process.kill(STOP_SIGNAL, @pid)
      end

      private

      # @param waited [Array(Integer, Process::Status), nil] what `wait2` answered
      # @return [Process::Status, nil] the status, when the child was reaped
      sig { params(waited: T.nilable([Integer, Process::Status])).returns(T.nilable(Process::Status)) }
      def reaped(waited)
        return nil if waited.nil?

        _pid, status = waited
        status
      end
    end
  end
end

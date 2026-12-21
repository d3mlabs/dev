# typed: strict
# frozen_string_literal: true

require "open3"

module Dev
  module Agent
    # The process boundary under an agent run: the provider's command
    # started in the checkout with its stdio as the protocol's transport.
    # Injectable so a test may drive a fixture agent — a real process, the
    # suite's — through the same seam.
    class Spawner
      extend T::Sig

      # What a spawn leaves once the transport closes: the child's stderr,
      # whole, and its exit status (nil when it had to be killed).
      class Exit < T::Struct
        const :stderr, String
        const :exit_status, T.nilable(Integer)
      end

      # How long a child gets to exit on its own once its stdin closes —
      # ACP agents leave within milliseconds; one that lingers is killed.
      GRACE_SECONDS = 5

      # Start +argv+ in +chdir+ and hand its stdin and stdout to the block
      # (what the client writes to, what it reads from); stderr is
      # collected apart and handed back with the exit.
      #
      # @param argv [Array<String>] the command, never a shell string
      # @param chdir [String] the child's working directory
      # @param env [Hash{String => String}] overlay on the inherited environment
      # @yieldparam to_agent [IO] the child's stdin
      # @yieldparam from_agent [IO] the child's stdout
      # @return [Exit]
      # @raise [Errno::ENOENT] when the executable is not there
      sig do
        params(
          argv: T::Array[String],
          chdir: String,
          env: T::Hash[String, String],
          block: T.proc.params(to_agent: IO, from_agent: IO).void,
        ).returns(Exit)
      end
      def duplex(argv, chdir:, env: {}, &block)
        T.unsafe(Open3).popen3(env, *argv, chdir: chdir) do |stdin, stdout, stderr, waiter|
          stderr_reader = Thread.new { stderr.read.to_s }
          begin
            block.call(stdin, stdout)
          ensure
            stdin.close unless stdin.closed?
          end
          status = waiter.join(GRACE_SECONDS)&.value
          Process.kill("TERM", waiter.pid) if status.nil?
          Exit.new(stderr: stderr_reader.value, exit_status: status&.exitstatus)
        end
      end
    end
  end
end

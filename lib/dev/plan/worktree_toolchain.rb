# typed: strict
# frozen_string_literal: true

require "open3"
require "pathname"
require_relative "child_dev"

module Dev
  module Plan
    # What makes a fresh worktree runnable before the agent starts: `dev
    # up` in it (dev#1143). A worktree shares its repo's objects and
    # nothing else — not the operator's pins, gems or shadowenv — so the
    # checks the brief asks the agent to run (`dev test` first) need the
    # project's own `up` to have converged there. A tree without a
    # `dev.yml` declares no toolchain and is left as it is; an `up` that
    # fails makes the pass refuse before the agent starts, naming the
    # tree and what `up` said was missing.
    class WorktreeToolchain
      extend T::Sig

      # `dev up` failed in the worktree: the pass cannot run the suite there.
      class SetupFailedError < RuntimeError; end

      PROJECT_FILE = "dev.yml"
      UP_VERB = "up"
      # How many of `up`'s last lines the refusal carries.
      REPORTED_LINES = 20

      # @param dev [Array<String>] the dev command to run `up` as; this dev's own by default
      # @param err [IO, StringIO] where `up`'s output lands
      sig { params(dev: T::Array[String], err: T.any(IO, StringIO)).void }
      def initialize(dev: ChildDev::OWN_DEV, err: $stderr)
        @dev = dev
        @err = err
      end

      # Run `dev up` in the worktree, when it is a dev project.
      #
      # @param worktree [Pathname]
      # @return [Boolean] whether `up` ran — false for a tree without a `dev.yml`
      # @raise [SetupFailedError]
      sig { params(worktree: Pathname).returns(T::Boolean) }
      def install(worktree)
        return false unless (worktree / PROJECT_FILE).file?

        output, status = T.unsafe(Open3).capture2e(ChildDev::SCRUBBED_ENV, *@dev, UP_VERB, chdir: worktree.to_s)
        @err.write(output)
        return true if status.success?

        tail = output.lines.last(REPORTED_LINES).join.strip
        raise SetupFailedError,
          "`dev up` failed in #{worktree} (exit #{status.exitstatus}) — the worktree cannot run the suite:\n#{tail}"
      end
    end
  end
end

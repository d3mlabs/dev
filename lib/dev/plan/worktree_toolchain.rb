# typed: strict
# frozen_string_literal: true

require "open3"
require "pathname"
require_relative "../build_container"
require_relative "../container_engine"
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
    # tree and what `up` said was missing. A containerized project's `up`
    # stands a build container on the worktree, keyed by its path; that
    # container goes with the worktree (`uninstall`).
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
      # @param containers [Dev::BuildContainer, nil] the containers `up` stands on a worktree;
      #   resolved over the invoking user's engine on first use when nil
      sig { params(dev: T::Array[String], err: T.any(IO, StringIO), containers: T.nilable(Dev::BuildContainer)).void }
      def initialize(dev: ChildDev::OWN_DEV, err: $stderr, containers: nil)
        @dev = dev
        @err = err
        @containers = containers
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

      # Remove the build containers `up` stood on the worktree: every
      # container labelled with the worktree's workspace, running or not.
      # Called while the worktree is still there, so its path resolves to
      # the tree the containers were keyed on. An engine that is not
      # reachable lists nothing, and nothing is removed.
      #
      # @param worktree [Pathname]
      # @return [Array<String>] the names of the containers removed
      sig { params(worktree: Pathname).returns(T::Array[String]) }
      def uninstall(worktree)
        containers.reset_service!(worktree)
      end

      private

      # @return [Dev::BuildContainer]
      sig { returns(Dev::BuildContainer) }
      def containers
        @containers ||= Dev::BuildContainer.new(engine: Dev::ContainerEngine.resolve, ui: Dev::NoUi.new)
      end
    end
  end
end

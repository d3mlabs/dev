# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "open3"
require "pathname"
require_relative "lockfile"
require_relative "lockfile_store"

module Dev
  module Deps
    # The project's lock as the default branch has it on the remote, right
    # now. `dev cache gc` roots what this lock pins beside what the
    # checkout's own pins: the next job a host runs lands on main's lock
    # more often than on any one branch's, and the host may not have built
    # main in days.
    #
    # Read through `gh api repos/{owner}/{repo}/contents/deps.lock`, which
    # answers for the default branch when no ref is named and takes the
    # repository from the checkout's remote. A default branch with no
    # deps.lock pins nothing. No gh, no auth, no remote, or no network is
    # UnavailableError — the caller decides whether to go on without.
    class DefaultBranchLock
      extend T::Sig

      # The lock could not be read; the message says why.
      class UnavailableError < StandardError; end

      API_PATH = T.let("repos/{owner}/{repo}/contents/#{LockfileStore::DEPS_LOCK_FILE}".freeze, String)
      RAW_MEDIA_TYPE = "Accept: application/vnd.github.raw+json"

      # The subprocess boundary: runs gh in the checkout and captures what
      # it says.
      class Executor
        extend T::Sig

        # @param argv [Array<String>]
        # @param chdir [Pathname] the checkout, where gh finds the remote
        # @return [Array(String, String, Boolean)] stdout, stderr, success?
        sig { params(argv: String, chdir: Pathname).returns([String, String, T::Boolean]) }
        def capture(*argv, chdir:)
          out, err, status = Open3.capture3(*T.unsafe(argv), chdir: chdir.to_s)
          [out, err, status.success?]
        rescue Errno::ENOENT => e
          ["", e.message, false]
        end
      end

      # @param root [Pathname] the checkout whose remote names the repository
      # @param executor [Executor]
      # @param store [LockfileStore] what reads a deps.lock's text into a lock
      sig { params(root: Pathname, executor: Executor, store: LockfileStore).void }
      def initialize(root:, executor: Executor.new, store: LockfileStore.new(dir: root))
        @root = root
        @executor = executor
        @store = store
      end

      # @return [Lockfile] the default branch's lock; empty when it has none
      # @raise [UnavailableError]
      sig { returns(Lockfile) }
      def read
        out, err, ok = @executor.capture("gh", "api", "-H", RAW_MEDIA_TYPE, API_PATH, chdir: @root)
        return @store.parse(out) if ok
        return Lockfile::EMPTY if err.include?("HTTP 404")

        raise UnavailableError, "gh CLI not found" if err.include?("No such file")
        raise UnavailableError, "gh is not authenticated (gh auth login)" if err.include?("gh auth login")

        raise UnavailableError, err.strip.lines.first.to_s.strip
      end
    end
  end
end

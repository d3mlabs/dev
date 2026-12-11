# typed: strict
# frozen_string_literal: true

require "fileutils"
require "open3"
require "pathname"

module Dev
  module Clone
    # Clones GitHub repos through `gh`, so the fetch rides the user's gh auth
    # (dev is public and carries no credentials of its own — the same doctrine
    # as the learnings cache).
    class GhCloner
      extend T::Sig

      # `gh repo clone` failed (gh missing, unauthenticated, or a git error).
      class CloneFailedError < RuntimeError; end

      # `gh repo view` could not name the repo (gh missing, unauthenticated,
      # or no such repo visible to this login).
      class LookupFailedError < RuntimeError; end

      # Thin wrapper over the gh CLI boundary. Tests inject a fake.
      class Executor
        extend T::Sig

        # Run argv streaming its output, with the child's stdout redirected
        # to stderr: clone progress belongs with diagnostics, and `dev clone`'s
        # stdout is reserved for the machine payload (the destination path the
        # shell wrapper cds into).
        #
        # @param argv [Array<String>]
        # @return [Boolean] whether the command exited 0
        sig { params(argv: String).returns(T::Boolean) }
        def system(*argv)
          T.unsafe(Kernel).system(*argv, out: $stderr) ? true : false
        end

        # Run argv capturing its stdout; its stderr streams through, so gh's
        # own diagnostics reach the user.
        #
        # @param argv [Array<String>]
        # @return [Array(String, Boolean)] stdout, whether the command exited 0
        sig { params(argv: String).returns([String, T::Boolean]) }
        def capture(*argv)
          out, status = T.unsafe(Open3).capture2(*argv)
          [out, status.success?]
        rescue Errno::ENOENT
          ["", false]
        end
      end

      # @param executor [Executor] CLI boundary (injectable for tests)
      sig { params(executor: Executor).void }
      def initialize(executor: Executor.new)
        @executor = executor
      end

      # The repo's name as GitHub spells it: the owner's and repo's own
      # casing, and the current name after a rename or transfer. GitHub
      # resolves the typed name case-insensitively and through redirects;
      # the checkout layout needs the one spelling it settles on.
      #
      # @param full_name [String] "owner/repo" as typed
      # @return [String] "owner/repo" as GitHub reports it
      # @raise [LookupFailedError] when gh cannot name the repo
      sig { params(full_name: String).returns(String) }
      def canonical_full_name(full_name)
        out, ok = @executor.capture("gh", "repo", "view", full_name, "--json", "nameWithOwner", "--jq", ".nameWithOwner")
        canonical = out.strip
        return canonical if ok && !canonical.empty?

        raise LookupFailedError,
          "gh repo view #{full_name} failed — does the repo exist, and is gh authenticated? (gh auth login)"
      end

      # Clone full_name into destination, creating parent directories first
      # (the canonical layout's host/org levels may not exist yet).
      #
      # @param full_name [String] "owner/repo"
      # @param destination [Pathname] the target checkout directory
      # @return [void]
      # @raise [CloneFailedError] when the clone exits non-zero
      sig { params(full_name: String, destination: Pathname).void }
      def clone(full_name, destination)
        FileUtils.mkdir_p(destination.dirname)
        return if @executor.system("gh", "repo", "clone", full_name, destination.to_s)

        raise CloneFailedError, "gh repo clone #{full_name} failed — is gh authenticated? (gh auth login)"
      end
    end
  end
end

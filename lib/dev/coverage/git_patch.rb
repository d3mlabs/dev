# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/git"
require_relative "diff_base"
require_relative "patch"

module Dev
  module Coverage
    # The patch as this checkout's git reads it: the working tree against a
    # DiffBase — every committed, staged and unstaged change of a tracked
    # file, through `git diff -U0` — plus every line of each untracked file
    # git does not ignore, counted as added. The report `dev test` wrote
    # describes the working tree, so that is what is judged: the verdict
    # before anything is committed is the one CI gives after. In a job the
    # tree is clean and the two are the same diff.
    #
    # The base defaults to `origin/main` when the checkout has it, else
    # `main`; `--base` names another. The git CLI boundary is
    # Lifecycle::Git's; tests run this against real repositories.
    class GitPatch
      extend T::Sig

      # Neither default base is a ref in this checkout.
      class NoDefaultBaseError < RuntimeError; end

      # The named base is not a ref in this checkout.
      class BaseNotFoundError < RuntimeError; end

      DEFAULT_BASES = T.let(["origin/main", "main"].freeze, T::Array[String])
      # The prefixes are fixed so a `diff.noprefix` or `diff.mnemonicPrefix`
      # in the user's config cannot change what Patch reads.
      DIFF_ARGV = T.let(
        ["diff", "-U0", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/"].freeze,
        T::Array[String],
      )
      UNTRACKED_ARGV = T.let(["ls-files", "--others", "--exclude-standard", "-z"].freeze, T::Array[String])

      # @param git [Lifecycle::Git] over the repository root
      sig { params(git: Lifecycle::Git).void }
      def initialize(git:)
        @git = git
      end

      # The first of DEFAULT_BASES this checkout has.
      #
      # @return [String]
      # @raise [NoDefaultBaseError]
      sig { returns(String) }
      def default_base
        DEFAULT_BASES.find { |ref| ref?(ref) } || raise(
          NoDefaultBaseError,
          "neither #{DEFAULT_BASES.join(" nor ")} is a ref in this checkout — fetch main " \
            "(git fetch origin main:refs/remotes/origin/main) or pass --base <ref>",
        )
      end

      # Resolve a base ref to the commit the diff starts from.
      #
      # @param ref [String]
      # @return [DiffBase] the merge-base with HEAD when the history holds
      #   one, the ref's own commit otherwise
      # @raise [BaseNotFoundError]
      sig { params(ref: String).returns(DiffBase) }
      def base(ref)
        raise BaseNotFoundError, "'#{ref}' is not a ref in this checkout" unless ref?(ref)

        DiffBase.new(ref:, commit: @git.capture(["merge-base", ref, "HEAD"]).strip, merge_base: true)
      rescue Lifecycle::Git::CommandFailedError
        # `merge-base` fails only for no common ancestor once both ends
        # resolve: the shallow history, where the ref's tree is the start.
        DiffBase.new(ref:, commit: @git.capture(["rev-parse", "--verify", "#{ref}^{commit}"]).strip, merge_base: false)
      end

      # The working tree's patch against a base.
      #
      # @param base [DiffBase]
      # @return [Patch]
      sig { params(base: DiffBase).returns(Patch) }
      def read(base)
        tracked = Patch.parse(@git.capture(DIFF_ARGV + [base.commit]))
        Patch.new(lines: tracked.lines.merge(untracked_lines))
      end

      private

      # @param ref [String]
      # @return [Boolean] whether the ref names a commit in this checkout
      sig { params(ref: String).returns(T::Boolean) }
      def ref?(ref)
        @git.succeeds?(["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"])
      end

      # Every line of every untracked, unignored file, as added.
      #
      # @return [Hash{Pathname => Array<Integer>}] the files with a line
      sig { returns(Patch::Lines) }
      def untracked_lines
        @git.capture(UNTRACKED_ARGV).split("\0").to_h do |relative|
          path = Pathname(relative)
          [path, (1..line_count(@git.root + path)).to_a]
        end.reject { |_path, numbers| numbers.empty? }
      end

      # @param path [Pathname] absolute
      # @return [Integer] the file's lines as git would number them; 0 for
      #   what is not a regular file (a symlink to a directory)
      sig { params(path: Pathname).returns(Integer) }
      def line_count(path)
        return 0 unless path.file?

        File.foreach(path, mode: "rb").count
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/github_remote"

module Dev
  module Plan
    # The local side of a plan workspace: where plan files live
    # (`.cursor/plans/` in the repo), the `gh-<n>-<slug>.plan.md` naming
    # convention, and resolution of the repo's `owner/repo` from its origin
    # remote (repo-scoped plans target the repo you're standing in).
    class Workspace
      extend T::Sig

      class Error < RuntimeError; end

      PLAN_GLOB = "*.plan.md"

      # @return [Pathname]
      sig { returns(Pathname) }
      attr_reader :plans_dir

      # The local plan working copies, as the repo-relative .gitignore line
      # covering them — beside the path it covers, collected by
      # Dev::Footprint. The GitHub issue is canonical; the copies never commit.
      PLANS_SUBDIRS = T.let([".cursor", "plans"].freeze, T::Array[String])
      GITIGNORE_FOOTPRINT = T.let("#{PLANS_SUBDIRS.join("/")}/".freeze, String)

      # @param project_root [Pathname]
      # @param executor [Dev::Plan::CommandLine] CLI boundary (injectable for tests)
      sig { params(project_root: Pathname, executor: CommandLine).void }
      def initialize(project_root:, executor: CommandLine.new)
        @project_root = project_root
        @plans_dir = T.let(self.class.plans_dir_of(project_root), Pathname)
        @executor = executor
      end

      # "owner/repo" parsed from the workspace's origin remote.
      #
      # @return [String]
      # @raise [Error] when there is no origin remote or it isn't a GitHub URL
      sig { returns(String) }
      def origin_repo
        out, err, ok = @executor.capture("git", "-C", @project_root.to_s, "remote", "get-url", "origin")
        raise Error, "could not resolve the origin remote: #{err.strip}" unless ok

        parse_github_remote(out.strip)
      end

      # The conventional path for a linked plan.
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param title [String] issue title, slugified into the filename
      # @return [Pathname]
      sig { params(owner_repo: String, number: Integer, title: String).returns(Pathname) }
      def plan_path(owner_repo, number, title)
        @plans_dir / "gh-#{repo_prefix(owner_repo)}#{number}-#{self.class.slugify(title)}.plan.md"
      end

      # Where `dev plan split` renders the draft of one staged node: beside
      # the pulled plan, named by the plan and the node's slug in its
      # `## Subtasks`, so the drafts read as plan files in the editor.
      #
      # @param owner_repo [String] the plan's "owner/repo"
      # @param number [Integer] the plan's number
      # @param slug [String] the node's slug
      # @return [Pathname]
      sig { params(owner_repo: String, number: Integer, slug: String).returns(Pathname) }
      def draft_path(owner_repo, number, slug)
        @plans_dir / "split-gh-#{repo_prefix(owner_repo)}#{number}-#{slug}.plan.md"
      end

      # The drafts of a plan's staged split: every plan file whose draft
      # header names the plan, wherever it sits in the directory.
      #
      # @param plan [IssueRef] the plan being split
      # @return [Array<Pathname>] in name order
      sig { params(plan: IssueRef).returns(T::Array[Pathname]) }
      def split_draft_files(plan)
        return [] unless @plans_dir.directory?

        @plans_dir.glob(PLAN_GLOB).sort.select do |path|
          Content.parse(path.read).draft&.plan == plan
        end
      end

      # All plan files in the workspace carrying an ai-flow header.
      #
      # @return [Array<Pathname>]
      sig { returns(T::Array[Pathname]) }
      def linked_plan_files
        return [] unless @plans_dir.directory?

        @plans_dir.glob(PLAN_GLOB).sort.select do |path|
          !Content.parse(path.read).header.nil?
        end
      end

      class << self
        extend T::Sig

        # Where a checkout's plan files live — the one rule of the path,
        # for a workspace over this checkout and for a reader of another
        # checkout's (a board over a driver's record, dev#1280).
        #
        # @param project_root [Pathname] the checkout
        # @return [Pathname] `<project_root>/.cursor/plans`
        sig { params(project_root: Pathname).returns(Pathname) }
        def plans_dir_of(project_root)
          PLANS_SUBDIRS.reduce(project_root) { |path, segment| path / segment }
        end

        # @param title [String]
        # @return [String] filesystem-safe slug (bounded length)
        sig { params(title: String).returns(String) }
        def slugify(title)
          slug = title.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "")
          slug = slug[0, 40].to_s.sub(/-\z/, "")
          slug.empty? ? "plan" : slug
        end
      end

      private

      # What a file name carries of another repo's issue: its repo, so the
      # same number in two repos never collides; nothing for this checkout's.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [String] "repo-" or ""
      sig { params(owner_repo: String).returns(String) }
      def repo_prefix(owner_repo)
        (owner_repo == origin_repo_or_nil) ? "" : "#{owner_repo.split("/").fetch(1)}-"
      end

      # origin_repo, or nil when the workspace has no usable origin remote
      # (org-wide plans still need a filename, so this must not raise).
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def origin_repo_or_nil
        origin_repo
      rescue Error
        nil
      end

      # @param url [String] ssh or https remote URL
      # @return [String] "owner/repo"
      # @raise [Error] for non-GitHub remotes
      sig { params(url: String).returns(String) }
      def parse_github_remote(url)
        GithubRemote.owner_repo(url)
      rescue GithubRemote::NotGithubError => e
        raise Error, e.message
      end
    end
  end
end

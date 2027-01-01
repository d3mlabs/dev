# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/git"
require_relative "lock_dir"
require_relative "node_checkout"
require_relative "repository_lock"

module Dev
  module Plan
    # Where a repo's checkout is on this machine — what the in-process
    # executor runs a node's pass in. The checkout the driver runs from
    # when its origin is the repo; else the canonical layout `dev clone`
    # lands in under the search root (`$DEV_CD_ROOT`, default `~/src`):
    # `github.com/<owner>/<repo>`, matched as GitHub matches names, case
    # apart. A repo with no checkout here makes its nodes placeholders.
    # Each checkout answered carries its repository lock (dev#1368): the
    # machine's one lock on that repo's shared `.git`, under the
    # repository locks' dir.
    class Checkouts
      extend T::Sig

      HOST = "github.com"
      SEARCH_ROOT_ENV = "DEV_CD_ROOT"

      # @return [Pathname] the checkout the driver runs from
      sig { returns(Pathname) }
      attr_reader :project_root

      # @param project_root [Pathname] the checkout the driver runs from
      # @param origin_repo [String, nil] its origin "owner/repo"; nil when it has none
      # @param repository_locks [LockDir] the repository locks' dir
      # @param waiting [Proc, nil] told a repository lock's path once before a wait on another process; nil says nothing
      # @param search_root [Pathname] where `dev clone` lands checkouts
      sig do
        params(
          project_root: Pathname, origin_repo: T.nilable(String), repository_locks: LockDir, waiting: T.nilable(LockDir::Waiting), search_root: Pathname,
        ).void
      end
      def initialize(project_root:, origin_repo:, repository_locks:, waiting: nil, search_root: self.class.default_search_root)
        @project_root = project_root
        @origin_repo = origin_repo
        @repository_locks = repository_locks
        @waiting = waiting
        @search_root = search_root
      end

      class << self
        extend T::Sig

        # @param env [Hash{String => String, nil}]
        # @return [Pathname] `$DEV_CD_ROOT`, else `~/src`
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def default_search_root(env: ENV.to_h)
          configured = env[SEARCH_ROOT_ENV]
          configured && !configured.empty? ? Pathname(configured).expand_path : Pathname(Dir.home) / "src"
        end
      end

      # @param owner_repo [String] "owner/repo"
      # @return [Pathname, nil] the checkout, nil when this machine has none
      sig { params(owner_repo: String).returns(T.nilable(Pathname)) }
      def locate(owner_repo)
        return @project_root if @origin_repo&.casecmp?(owner_repo)

        owner, name = owner_repo.split("/", 2)
        return nil if owner.nil? || name.nil?

        owner_dir = child_named(@search_root / HOST, owner)
        checkout = owner_dir && child_named(owner_dir, name)
        checkout if checkout && (checkout / ".git").exist?
      end

      # @param owner_repo [String] "owner/repo"
      # @return [NodeCheckout, nil] the checkout as a node's passes use it, nil when this machine has none
      sig { params(owner_repo: String).returns(T.nilable(NodeCheckout)) }
      def checkout(owner_repo)
        path = locate(owner_repo)
        return nil unless path

        NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: path), repository_lock: repository_lock(owner_repo))
      end

      private

      # @param owner_repo [String] "owner/repo"
      # @return [RepositoryLock] the machine's lock on the repo's shared `.git`
      sig { params(owner_repo: String).returns(RepositoryLock) }
      def repository_lock(owner_repo)
        RepositoryLock.new(locks: @repository_locks, owner_repo: owner_repo, waiting: @waiting)
      end

      # @param dir [Pathname]
      # @param name [String]
      # @return [Pathname, nil] the subdirectory whose name matches, case apart
      sig { params(dir: Pathname, name: String).returns(T.nilable(Pathname)) }
      def child_named(dir, name)
        return nil unless dir.directory?

        dir.children.find { |child| child.directory? && child.basename.to_s.casecmp?(name) }
      end
    end
  end
end

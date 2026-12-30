# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/git"
require_relative "node_checkout"

module Dev
  module Plan
    # Where a repo's checkout is on this machine — what the in-process
    # executor runs a node's pass in. The checkout the driver runs from
    # when its origin is the repo; else the canonical layout `dev clone`
    # lands in under the search root (`$DEV_CD_ROOT`, default `~/src`):
    # `github.com/<owner>/<repo>`, matched as GitHub matches names, case
    # apart. A repo with no checkout here makes its nodes placeholders.
    class Checkouts
      extend T::Sig

      HOST = "github.com"
      SEARCH_ROOT_ENV = "DEV_CD_ROOT"

      # @return [Pathname] the checkout the driver runs from — where a
      #   sub-plan's driver runs too, its refs fully qualified
      sig { returns(Pathname) }
      attr_reader :project_root

      # @param project_root [Pathname] the checkout the driver runs from
      # @param origin_repo [String, nil] its origin "owner/repo"; nil when it has none
      # @param search_root [Pathname] where `dev clone` lands checkouts
      sig { params(project_root: Pathname, origin_repo: T.nilable(String), search_root: Pathname).void }
      def initialize(project_root:, origin_repo:, search_root: self.class.default_search_root)
        @project_root = project_root
        @origin_repo = origin_repo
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
        NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: path)) if path
      end

      private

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

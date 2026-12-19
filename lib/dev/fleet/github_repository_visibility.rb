# typed: strict
# frozen_string_literal: true

require "dev/runner_registry"
require_relative "repository_visibility"

module Dev
  module Fleet
    # RepositoryVisibility as GitHub records it, through the runner
    # registry's repository read (`gh api repos/<owner>/<repo>`).
    class GithubRepositoryVisibility < RepositoryVisibility
      extend T::Sig

      # @param registry [Dev::RunnerRegistry] the GitHub boundary
      sig { params(registry: RunnerRegistry).void }
      def initialize(registry: RunnerRegistry.new)
        super()
        @registry = registry
      end

      # @param repo [String] "owner/repo"
      # @return [Boolean]
      # @raise [Dev::RunnerRegistry::QueryError] when the repo cannot be read
      sig { override.params(repo: String).returns(T::Boolean) }
      def public?(repo)
        @registry.repository(repo).public?
      end
    end
  end
end

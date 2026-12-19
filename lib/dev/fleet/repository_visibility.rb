# typed: strict
# frozen_string_literal: true

module Dev
  module Fleet
    # The port the planner asks one question of GitHub through: is this
    # repo public? Asked only for a repo a pool selects into a group no
    # role pins to a workflow — the one fact of the plan that is not the
    # pools file's or the lock's, and the one `dev runner register`
    # refuses on the same grounds (RunnerGroups#admit!): an approved fork
    # PR's YAML could land on the runners. GithubRepositoryVisibility asks
    # GitHub; a test answers from a table.
    class RepositoryVisibility
      extend T::Sig
      extend T::Helpers
      abstract!

      # @param repo [String] "owner/repo"
      # @return [Boolean] whether GitHub records the repo as public
      sig { abstract.params(repo: String).returns(T::Boolean) }
      def public?(repo); end
    end
  end
end

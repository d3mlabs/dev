# typed: strict
# frozen_string_literal: true

require "dev/runner_role"

module Dev
  module Fleet
    # The port a workflow lint reads another project's roles through
    # (dev#1085): the roles a project's dev.yml declares at a ref — the
    # labels a reusable workflow of that project lands its jobs on, which
    # the workflow's own `runs-on` (an expression over the caller's
    # inputs) does not spell. The shell answers from the project's repo
    # through gh (Cli::GithubRoleDeclarations); a test answers from a
    # table.
    class RoleDeclarations
      extend T::Sig
      extend T::Helpers
      abstract!

      # The project's roles cannot be read: gh refused, or its
      # `runner_roles:` is malformed.
      class ReadError < RuntimeError; end

      # The roles the project declares at the ref, references excluded
      # — a reference carries no labels of its own.
      #
      # @param repo [String] "owner/repo"
      # @param ref [String] the ref a `uses:` names (`v1`, `main`, a sha)
      # @return [Array<Dev::RunnerRole::Declaration>] none when the project declares no roles there, or keeps no dev.yml
      # @raise [ReadError]
      sig { abstract.params(repo: String, ref: String).returns(T::Array[RunnerRole::Declaration]) }
      def at(repo:, ref:); end
    end
  end
end

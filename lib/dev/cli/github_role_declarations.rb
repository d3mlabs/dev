# typed: strict
# frozen_string_literal: true

require "dev/fleet/role_declarations"
require "dev/runner_role"
require_relative "role_address_loader"
require_relative "runner_role_parser"

module Dev
  module Cli
    # The roles a project declares at a ref, read from its repo through
    # gh (Fleet::RoleDeclarations over RoleAddressLoader): what an
    # adopter's `dev ci lint` holds a reusable workflow's `uses:
    # owner/repo/…@ref` against.
    class GithubRoleDeclarations < Fleet::RoleDeclarations
      extend T::Sig

      # @param loader [RoleAddressLoader] the gh reads of a project's dev.yml
      sig { params(loader: RoleAddressLoader).void }
      def initialize(loader: RoleAddressLoader.new)
        super()
        @loader = loader
      end

      # @param repo [String] "owner/repo"
      # @param ref [String] the ref a `uses:` names
      # @return [Array<Dev::RunnerRole::Declaration>]
      # @raise [ReadError]
      sig { override.params(repo: String, ref: String).returns(T::Array[RunnerRole::Declaration]) }
      def at(repo:, ref:)
        @loader.declarations(repo: repo, ref: ref)
      rescue RoleAddressLoader::QueryError, RunnerRoleParser::RunnerRoleError => e
        raise ReadError, "the roles of #{repo} at #{ref} could not be read: #{e.message}"
      end
    end
  end
end

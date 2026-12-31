# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/github_role_declarations"
require "dev/cli/role_address_loader"
require "dev/cli/runner_role_parser"
require "dev/runner_setup"

# The shell's answer to Fleet::RoleDeclarations: a project's roles at a
# ref read through gh, every loader refusal the port's one ReadError.
transform!(RSpock::AST::Transformation)
class Dev::Cli::GithubRoleDeclarationsTest < Minitest::Test
  # The Executor seam answering each argv from a table; nothing spawned.
  class CannedGh < Dev::RunnerSetup::Executor
    def initialize(answers)
      super()
      @answers = answers
    end

    def capture(*argv, chdir: nil, stdin: nil)
      @answers.fetch(argv)
    end
  end

  DEV_YML_AT_V1 = ["gh", "api", "-X", "GET", "-H", "Accept: application/vnd.github.raw", "-f", "ref=v1", "repos/d3mlabs/ai-flow/contents/dev.yml"].freeze

  def declarations(answer)
    loader = Dev::Cli::RoleAddressLoader.new(executor: CannedGh.new(DEV_YML_AT_V1 => answer), parser: Dev::Cli::RunnerRoleParser.new)
    Dev::Cli::GithubRoleDeclarations.new(loader: loader)
  end

  test "the roles a project declares at the ref, as the loader reads them" do
    Given
    source = declarations(["runner_roles:\n  agent:\n    labels: [ai-ask, ai-edit]\n    group: ai-flow\n", "", true])

    When
    roles = source.at(repo: "d3mlabs/ai-flow", ref: "v1")

    Then
    roles.map(&:name) == ["agent"]
    roles.first.labels == ["ai-ask", "ai-edit"]
  end

  test "a refusal of the loader's — #{why} — is the port's ReadError naming the project and the ref" do
    Given
    source = declarations(answer)

    When
    source.at(repo: "d3mlabs/ai-flow", ref: "v1")

    Then
    e = raises Dev::Fleet::RoleDeclarations::ReadError
    e.message.start_with?("the roles of d3mlabs/ai-flow at v1 could not be read: ")
    e.message.include?(fragment)

    Where
    why | answer | fragment
    "gh refused" | ["", "gh: Bad credentials (HTTP 401)", false] | "HTTP 401"
    "the roles are malformed" | ["runner_roles:\n  agent: 3\n", "", true] | "needs a mapping"
  end
end

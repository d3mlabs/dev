# typed: false
# frozen_string_literal: true

require "pathname"
require "tmpdir"

require "test_helper"
require "dev/cli/execution_context"
require "dev/cli/role_address_loader"
require "dev/cli/role_resolver"
require "dev/lifecycle/project_version"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RoleResolverTest < Minitest::Test
  # The loader's seam: answers each address from a table and records
  # what it was asked. gh is never reached.
  class CannedLoader < Dev::Cli::RoleAddressLoader
    attr_reader :loads

    def initialize(answers)
      super(executor: nil)
      @answers = answers
      @loads = []
    end

    def load(address)
      @loads << address
      @answers.fetch(address)
    end
  end

  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: %w[ai-ask ai-edit], group: "ai-flow", workflows: [".github/workflows/ai-commands.yml"], job_identity: "ai-agent",
  )
  ADDRESSED_AGENT = Dev::RunnerRole::AddressedDeclaration.new(address: AGENT_ADDRESS, ref: "v2", version: "2.4.1", declaration: AGENT_DECLARATION)
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")
  FARM = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], group: "ue-farm", workflows: [".github/workflows/build.yml"], job_identity: "ue-builder")
  NO_CHECKOUT = -> { raise "the checkout's repo was asked for" }

  test "an address is read through the loader and bound as the declaring project's own role, from any directory — #{where}" do
    Given
    loader = CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader).resolve("d3mlabs/ai-flow:agent", project: project, checkout_repo: NO_CHECKOUT)

    Then "the role is ai-flow's, pinned at its series; the address and the tag read ride along"
    resolution == Dev::Cli::RoleResolver::Resolution.new(
      role: AGENT_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1"), address: AGENT_ADDRESS, ref: "v2",
    )
    resolution.role.declared?
    loader.loads == [AGENT_ADDRESS]

    Where
    where                   | project
    "outside a checkout"    | nil
    "inside one"            | Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "agent" => FARM })
  end

  test "an address with a ref hands the loader the ref and reports the ref read" do
    Given
    at_main = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent@main")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: at_main, ref: "main", version: "3.0.0", declaration: AGENT_DECLARATION)
    loader = CannedLoader.new(at_main => read)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader).resolve("d3mlabs/ai-flow:agent@main", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    resolution.address == at_main
    resolution.ref == "main"
    resolution.role.group.workflows == ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v3"]
  end

  test "a name the checkout declares is bound to the checkout's repo at its series, read from the tree; its address is the checkout's, no ref" do
    Given "a checkout at 2.3.0 declaring ue-farm"
    root = Dir.mktmpdir
    File.write(File.join(root, Dev::Lifecycle::ProjectVersion::FILE_NAME), "2.3.0\n")
    project = Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new(root), engine: nil, runner_roles: { "ue-farm" => FARM })
    loader = CannedLoader.new({})

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader).resolve("ue-farm", project: project, checkout_repo: -> { "d3mlabs/cellbound-3d" })

    Then
    resolution == Dev::Cli::RoleResolver::Resolution.new(
      role: FARM.bind(repo: "d3mlabs/cellbound-3d", version: "2.3.0"),
      address: Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm"), ref: nil,
    )
    loader.loads == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a name the checkout references is read at the address the reference aliases and bound as the lane's shape; the address and the tag read ride along" do
    Given
    project = Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "agent" => AGENT_REFERENCE })
    loader = CannedLoader.new(AGENT_ADDRESS => ADDRESSED_AGENT)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader).resolve("agent", project: project, checkout_repo: NO_CHECKOUT)

    Then
    resolution == Dev::Cli::RoleResolver::Resolution.new(role: AGENT_DECLARATION.as_referenced, address: AGENT_ADDRESS, ref: "v2")
    resolution.role.referenced?
    loader.loads == [AGENT_ADDRESS]
  end

  test "a bare name the checkout does not state — #{where} — is refused naming the three ways to state it; nothing read" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader).resolve("agent", project: project, checkout_repo: NO_CHECKOUT)

    Then
    error = raises Dev::Cli::RoleResolver::UndeclaredRoleError
    error.message.include?("runner role 'agent' is not declared in #{whose} dev.yml")
    error.message.include?("runner_roles: { agent: { labels: [...] } }")
    error.message.include?("agent: { from: owner/repo }")
    error.message.include?("--role owner/repo:agent")
    loader.loads == []

    Where
    where                                    | project                                                                                                                              | whose
    "outside a checkout"                     | nil                                                                                                                                  | "a"
    "in a checkout declaring other roles"    | Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "ue-farm" => FARM }) | "this checkout's"
  end

  test "a spelling that names a repo but is not an address is the address grammar's refusal, before any read" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader).resolve("d3mlabs/ai-flow", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    raises Dev::RunnerRole::Address::MalformedAddressError
    loader.loads == []
  end
end

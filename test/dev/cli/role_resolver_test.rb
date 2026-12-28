# typed: false
# frozen_string_literal: true

require "pathname"
require "tmpdir"

require "test_helper"
require "dev/cli/execution_context"
require "dev/cli/role_address_loader"
require "dev/cli/role_resolver"
require "dev/deps/dependency"
require "dev/lifecycle/project_version"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/runner_setup"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RoleResolverTest < Minitest::Test
  # The loader's seam: answers each address from a table and records
  # what it was asked. gh is never reached.
  class CannedLoader < Dev::Cli::RoleAddressLoader
    attr_reader :loads

    def initialize(answers)
      super()
      @answers = answers
      @loads = []
    end

    def load(address)
      @loads << address
      @answers.fetch(address)
    end
  end

  # A gh that answers each argv from a table: the real loader's Executor
  # seam, for the reads a reference's series decides between.
  class CannedGh < Dev::RunnerSetup::Executor
    def initialize(answers)
      super()
      @answers = answers
    end

    def capture(*argv, chdir: nil, stdin: nil, env: {})
      @answers.fetch(argv)
    end
  end

  REVIEWER_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:reviewer")
  REVIEWER_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "reviewer", labels: %w[ai-ask ai-edit], group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  ADDRESSED_REVIEWER = Dev::RunnerRole::AddressedDeclaration.new(address: REVIEWER_ADDRESS, repo: REVIEWER_ADDRESS.repo, ref: "v2", version: "2.4.1", declaration: REVIEWER_DECLARATION)
  REVIEWER_REFERENCE = Dev::RunnerRole::Reference.new(name: "reviewer", declaring_repo: "d3mlabs/ai-flow")
  FARM = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], group: "ue-farm", confinement: Dev::RunnerRole::Confinement::CONFINED)
  NO_CHECKOUT = -> { raise "the checkout's repo was asked for" }
  # The lock's seam: a resolver over a lock the test states, no file read.
  NO_LOCK = ->(root) { raise "the lock at #{root} was asked for" }
  ELSEWHERE = Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "reviewer" => REVIEWER_REFERENCE })

  class << self
    # A gh pin of ai-flow at +version+, as the lock holds one.
    def ai_flow_pin(version)
      Dev::Deps::Dependency.new(name: "ai-flow", integration: :gh, group: :app, version: version, hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" })
    end

    # The gh read of a file in ai-flow at a ref (none: the default branch).
    def read_of(path, ref: nil)
      at = ref ? ["-f", "ref=#{ref}"] : []
      ["gh", "api", "-X", "GET", "-H", "Accept: application/vnd.github.raw", *at, "repos/d3mlabs/ai-flow/contents/#{path}"].freeze
    end
  end

  # ai-flow's declaration of the reviewer role as its 1.x and 2.x series
  # state it: the labels moved with the major.
  AI_FLOW_DEV_YML_V1 = "runner_roles:\n  reviewer:\n    labels: [ai-ask, ai-edit]\n    confined: true\n"
  AI_FLOW_DEV_YML_V2 = "runner_roles:\n  reviewer:\n    labels: [ai-ask, ai-edit, ai-build]\n    confined: true\n"
  # ai-flow's main at 2.4.1, its v1 tag at 1.9.3: what each file reads.
  AI_FLOW_READS = {
    read_of("VERSION") => ["2.4.1\n", "", true],
    read_of("dev.yml", ref: "v2") => [AI_FLOW_DEV_YML_V2, "", true],
    read_of("VERSION", ref: "v1") => ["1.9.3\n", "", true],
    read_of("dev.yml", ref: "v1") => [AI_FLOW_DEV_YML_V1, "", true],
  }.freeze

  test "an address is read through the loader and bound as the declaring project's own role, from any directory — #{where}" do
    Given
    loader = CannedLoader.new(REVIEWER_ADDRESS => ADDRESSED_REVIEWER)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).resolve("d3mlabs/ai-flow:reviewer", project: project, checkout_repo: NO_CHECKOUT)

    Then "the role is ai-flow's, pinned at its series; the address, the tag read and the version there ride along"
    resolution == Dev::Cli::RoleResolver::Resolution.new(
      role: REVIEWER_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1"), address: REVIEWER_ADDRESS, ref: "v2", version: "2.4.1",
    )
    resolution.role.declared?
    loader.loads == [REVIEWER_ADDRESS]

    Where
    where                   | project
    "outside a checkout"    | nil
    "inside one"            | Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "reviewer" => FARM })
  end

  test "an address with a ref hands the loader the ref and reports the ref read" do
    Given
    at_main = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:reviewer@main")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: at_main, repo: at_main.repo, ref: "main", version: "3.0.0", declaration: REVIEWER_DECLARATION)
    loader = CannedLoader.new(at_main => read)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).resolve("d3mlabs/ai-flow:reviewer@main", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    resolution.address == at_main
    resolution.ref == "main"
    resolution.role.version == "3.0.0"
  end

  test "the pinned form (<project>:<name>[@<version>]) is refused by #{verb} naming the repo form: a pinned role is the fleet plan's to read, and nothing is loaded" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).public_send(verb, text, project: ELSEWHERE, checkout_repo: NO_CHECKOUT)

    Then
    error = raises Dev::Cli::RoleResolver::PinnedRoleError
    error.message == "--role #{text} names runner role 'reviewer' in ai-flow's pinned roles archive — the fleet's plan reads roles there " \
      "(plans#105); the runner verbs read a role from its project's dev.yml: --role owner/ai-flow:reviewer"
    loader.loads == []

    Where
    verb         | text
    :resolve     | "ai-flow:reviewer"
    :resolve     | "ai-flow:reviewer@1.3.0"
    :declaring   | "ai-flow:reviewer@1.3.0"
  end

  test "a name the checkout declares is bound to the checkout's repo at its series, read from the tree; its address is the checkout's, no ref" do
    Given "a checkout at 2.3.0 declaring ue-farm"
    root = Dir.mktmpdir
    File.write(File.join(root, Dev::Lifecycle::ProjectVersion::FILE_NAME), "2.3.0\n")
    project = Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new(root), engine: nil, runner_roles: { "ue-farm" => FARM })
    loader = CannedLoader.new({})

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).resolve("ue-farm", project: project, checkout_repo: -> { "d3mlabs/cellbound-3d" })

    Then
    resolution == Dev::Cli::RoleResolver::Resolution.new(
      role: FARM.bind(repo: "d3mlabs/cellbound-3d", version: "2.3.0"),
      address: Dev::RunnerRole::Address.parse("d3mlabs/cellbound-3d:ue-farm"), ref: nil, version: "2.3.0",
    )
    loader.loads == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a name the checkout references is read at the address the reference aliases, at the series the checkout's lock pins the project at, and bound as the lane's shape; the address and the tag read ride along" do
    Given "a checkout locked on ai-flow 1.x"
    at_v1 = REVIEWER_ADDRESS.at("v1")
    read = Dev::RunnerRole::AddressedDeclaration.new(address: at_v1, repo: at_v1.repo, ref: "v1", version: "1.9.3", declaration: REVIEWER_DECLARATION)
    loader = CannedLoader.new(at_v1 => read)
    roots = []
    lock_reader = ->(root) {
      roots << root
      [ai_flow_pin("v1.9.3")]
    }

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: lock_reader).resolve("reviewer", project: ELSEWHERE, checkout_repo: NO_CHECKOUT)

    Then "the checkout's lock was read, the loader asked for the role at v1, and v1 is the ref the record will keep, 1.9.3 the version there"
    roots == [Pathname.new("/tmp/elsewhere")]
    resolution == Dev::Cli::RoleResolver::Resolution.new(role: REVIEWER_DECLARATION.as_referenced, address: at_v1, ref: "v1", version: "1.9.3")
    resolution.role.referenced?
    resolution.address.without_ref == REVIEWER_ADDRESS
    loader.loads == [at_v1]
  end

  test "a name the checkout references, with a lock pinning nothing from the declaring project, is read at the project's own series tag" do
    Given
    loader = CannedLoader.new(REVIEWER_ADDRESS => ADDRESSED_REVIEWER)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: ->(_root) { [] }).resolve("reviewer", project: ELSEWHERE, checkout_repo: NO_CHECKOUT)

    Then
    resolution == Dev::Cli::RoleResolver::Resolution.new(role: REVIEWER_DECLARATION.as_referenced, address: REVIEWER_ADDRESS, ref: "v2", version: "2.4.1")
    loader.loads == [REVIEWER_ADDRESS]
  end

  test "over gh, with ai-flow's main at 2.x — #{who} reads the #{series} declaration" do
    Given "ai-flow's main at 2.4.1 and its v1 tag at 1.9.3, each series declaring reviewer with its own labels"
    resolver = Dev::Cli::RoleResolver.new(loader: Dev::Cli::RoleAddressLoader.new(executor: CannedGh.new(AI_FLOW_READS)), lock_reader: ->(_root) { pins })

    When
    resolution = resolver.resolve(role, project: ELSEWHERE, checkout_repo: NO_CHECKOUT)

    Then "the series read is the tag the caller's workflows call, and the record's ref names it"
    resolution.ref == series
    resolution.role.labels == labels
    resolution.address.without_ref == REVIEWER_ADDRESS

    Where
    who                                               | role                       | pins                    | series | labels
    "an adopter locked at 1.x (its workflows at @v1)" | "reviewer"                 | [ai_flow_pin("v1.9.3")] | "v1"   | %w[ai-ask ai-edit]
    "an adopter pinning nothing from ai-flow"         | "reviewer"                 | []                      | "v2"   | %w[ai-ask ai-edit ai-build]
    "a typed address (the owner, from any directory)" | "d3mlabs/ai-flow:reviewer" | [ai_flow_pin("v1.9.3")] | "v2"   | %w[ai-ask ai-edit ai-build]
  end

  test "a lock pinning the declaring project at a version of no series is the reference's refusal, before anything is read" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader, lock_reader: ->(_root) { [ai_flow_pin("latest")] }).resolve("reviewer", project: ELSEWHERE, checkout_repo: NO_CHECKOUT)

    Then
    error = raises Dev::RunnerRole::Reference::PinNamesNoSeriesError
    error.message.include?("this checkout's lock pins at \"latest\"")
    loader.loads == []
  end

  test "a bare name the checkout does not state — #{where} — is refused naming the three ways to state it; nothing read" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).resolve("reviewer", project: project, checkout_repo: NO_CHECKOUT)

    Then
    error = raises Dev::Cli::RoleResolver::UndeclaredRoleError
    error.message.include?("runner role 'reviewer' is not declared in #{whose} dev.yml")
    error.message.include?("runner_roles: { reviewer: { labels: [...] } }")
    error.message.include?("reviewer: { from: owner/repo }")
    error.message.include?("--role owner/repo:reviewer")
    loader.loads == []

    Where
    where                                    | project                                                                                                                              | whose
    "outside a checkout"                     | nil                                                                                                                                  | "a"
    "in a checkout declaring other roles"    | Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "ue-farm" => FARM }) | "this checkout's"
  end

  test "a builtin's bare name nothing states — #{where} — is refused by #{verb} naming the register run that enrolls it with the pool's labels; nothing read" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).public_send(verb, name, project: project, checkout_repo: NO_CHECKOUT)

    Then
    error = raises Dev::Cli::RoleResolver::BuiltinRoleError
    error.message == "runner role '#{name}' is dev's builtin #{name} role, declared by no dev.yml — its labels are the pool's: " \
      "`dev runner register --role #{name} --labels <labels>` (with --org --group <group> for a pool at the org)"
    loader.loads == []

    Where
    where                                    | verb        | name         | project
    "outside a checkout"                     | :resolve    | "agent"      | nil
    "outside a checkout"                     | :declaring  | "agent"      | nil
    "in a checkout declaring other roles"    | :resolve    | "agent"      | Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "ue-farm" => FARM })
    "outside a checkout"                     | :resolve    | "build-host" | nil
  end

  test "a spelling that names a repo but is not an address is the address grammar's refusal, before any read — #{how}" do
    Given
    loader = CannedLoader.new({})
    resolver = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK)

    When
    resolver.public_send(how, text, project: nil, checkout_repo: NO_CHECKOUT)

    Then
    raises Dev::RunnerRole::Address::MalformedAddressError
    loader.loads == []

    Where
    how          | text
    :resolve     | "d3mlabs/ai-flow"
    :declaring   | "d3mlabs/ai-flow:"
  end

  # --- declaring: the role as its own project declares it -----------------

  test "declaring a referenced name reads the same address and binds the declaring project's own role — the pool, not the lane's shape" do
    Given
    project = Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new("/tmp/elsewhere"), engine: nil, runner_roles: { "reviewer" => REVIEWER_REFERENCE })
    loader = CannedLoader.new(REVIEWER_ADDRESS => ADDRESSED_REVIEWER)

    When
    resolution = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).declaring("reviewer", project: project, checkout_repo: NO_CHECKOUT)

    Then "ai-flow's role, bound at ai-flow's version; the same address, ref and version as #resolve reports"
    resolution == Dev::Cli::RoleResolver::Resolution.new(
      role: REVIEWER_DECLARATION.bind(repo: "d3mlabs/ai-flow", version: "2.4.1"), address: REVIEWER_ADDRESS, ref: "v2", version: "2.4.1",
    )
    resolution.role.declared?
    resolution.role.group == Dev::RunnerGroupContract.new(name: "ai-flow")
    loader.loads == [REVIEWER_ADDRESS]
  end

  test "declaring an address or a name the checkout declares answers what #resolve answers — #{what}" do
    Given
    root = Dir.mktmpdir
    File.write(File.join(root, Dev::Lifecycle::ProjectVersion::FILE_NAME), "2.3.0\n")
    project = Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new(root), engine: nil, runner_roles: { "ue-farm" => FARM })
    loader = CannedLoader.new(REVIEWER_ADDRESS => ADDRESSED_REVIEWER)
    resolver = Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK)
    checkout_repo = -> { "d3mlabs/cellbound-3d" }

    Expect
    resolver.declaring(text, project: project, checkout_repo: checkout_repo) == resolver.resolve(text, project: project, checkout_repo: checkout_repo)

    Cleanup
    FileUtils.rm_rf(root)

    Where
    what                   | text
    "an address"           | "d3mlabs/ai-flow:reviewer"
    "a declaration's name" | "ue-farm"
  end

  test "declaring a bare name nothing states is the same refusal as #resolve's" do
    Given
    loader = CannedLoader.new({})

    When
    Dev::Cli::RoleResolver.new(loader: loader, lock_reader: NO_LOCK).declaring("reviewer", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    error = raises Dev::Cli::RoleResolver::UndeclaredRoleError
    error.message.include?("--role owner/repo:reviewer")
    loader.loads == []
  end

  private

  def ai_flow_pin(version)
    self.class.ai_flow_pin(version)
  end
end

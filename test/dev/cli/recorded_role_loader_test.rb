# typed: false
# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "test_helper"
require "dev/cli/recorded_role_loader"
require "dev/cli/role_address_loader"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/slot_registration"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RecordedRoleLoaderTest < Minitest::Test
  # @return [String] the test's scratch dir — what a Where row stands a checkout in
  attr_reader :tmp

  def setup
    @tmp = Dir.mktmpdir("recorded-role-loader-")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
    super
  end

  # A role address reader that answers from a table and records what it
  # was asked (the GitHub read RoleAddressLoader makes).
  class CannedAddresses < Dev::Cli::RoleAddressLoader
    attr_reader :asked

    def initialize(answers)
      super()
      @answers = answers
      @asked = []
    end

    def load(address)
      @asked << address.to_s
      @answers.fetch(address.name)
    end
  end

  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: AGENT_LABELS, group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  ADDRESSED_AGENT = Dev::RunnerRole::AddressedDeclaration.new(address: AGENT_ADDRESS, repo: AGENT_ADDRESS.repo, ref: "v2", version: "2.4.1", declaration: AGENT_DECLARATION)
  # ai-flow's own agent role, as the address reads it: the group contract
  # at its series, the address on it.
  AI_FLOW_AGENT = ADDRESSED_AGENT.bind
  # The checkout's lock pinning ai-flow at a 1.x release.
  AI_FLOW_AT_1X = Dev::Deps::Dependency.new(
    name: "ai-flow", integration: :gh, group: :app, version: "v1.9.3", hash: "SHA256=#{"b" * 64}", source: "c0ffee", metadata: { "repo" => "d3mlabs/ai-flow" },
  )
  DEV_YML = <<~YAML
    name: cellbound-3d
    runner_roles:
      ue-farm:
        labels: [ue, gpu]
        group: ue-farm
        confined: true
      agent:
        from: d3mlabs/ai-flow
  YAML

  test "the roles a recorded checkout declares bind to the record's repo at the checkout's series; its references are read at the addresses they alias, at the series its lock pins each project at, as the declaring projects' own roles" do
    Given "a checkout at 3.4.1 declaring ue-farm and referencing agent, locked on ai-flow 1.x; a record of a register run from it"
    root = checkout(DEV_YML, version: "3.4.1", pins: [AI_FLOW_AT_1X])
    registration = registration(checkout: root.to_s, repo: "d3mlabs/cellbound-3d")
    references = CannedAddresses.new("agent" => ADDRESSED_AGENT)

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration, remote: true)

    Then "the declaration is bound as the record's repo spells it — gh not asked — and the reference as ai-flow's own role, read at d3mlabs/ai-flow:agent@v1"
    roles.keys == %w[ue-farm agent]
    roles.fetch("ue-farm").group == Dev::RunnerGroupContract.new(name: "ue-farm")
    roles.fetch("ue-farm").version == "3.4.1"
    roles.fetch("ue-farm").confined?
    roles.fetch("agent") == AI_FLOW_AGENT
    roles.fetch("agent").address == AGENT_ADDRESS
    references.asked == ["d3mlabs/ai-flow:agent@v1"]
  end

  test "a recorded checkout #{what} reads its references at the declaring projects' own series tags" do
    Given
    root = checkout(DEV_YML, version: "3.4.1", pins: pins)
    references = CannedAddresses.new("agent" => ADDRESSED_AGENT)

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration(checkout: root.to_s, repo: "d3mlabs/cellbound-3d"), remote: true)

    Then
    roles.fetch("agent") == AI_FLOW_AGENT
    references.asked == ["d3mlabs/ai-flow:agent"]

    Where
    what                                  | pins
    "with no lock"                        | nil
    "whose lock pins nothing from ai-flow" | []
  end

  # plans#95: a slot registered by address, from no checkout, keeps the
  # address and the ref on its record; status holds it against the
  # declaration read there, wherever it runs.
  test "a record naming a role address is read there, at the ref the record keeps — #{what}" do
    Given
    references = CannedAddresses.new("agent" => ADDRESSED_AGENT)
    registration = Dev::SlotRegistration.new(
      checkout: checkout_path.call(self), repo: "d3mlabs/ai-flow", org: true, role: "d3mlabs/ai-flow:agent", repo_given: false, confined_as: "ai-agent",
      dev_version: "1.0.0", role_address: AGENT_ADDRESS, role_ref: ref,
    )

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration, remote: true)

    Then
    roles == { "agent" => AI_FLOW_AGENT }
    references.asked == [asked]

    Where
    what                                 | checkout_path | ref | asked
    "from no checkout, at the series"    | ->(_test) {}                                                   | "v2" | "d3mlabs/ai-flow:agent@v2"
    "from no checkout, from the tree"    | ->(_test) {}                                                   | nil  | "d3mlabs/ai-flow:agent"
    "from a checkout declaring no roles" | ->(test) { test.checkout("name: x\n", version: nil).to_s } | "v2" | "d3mlabs/ai-flow:agent@v2"
  end

  # plans#105: a slot a fleet deploy enrolls names its role in the fleet's
  # pinned archive — an archive this host has no lock to find.
  test "a record naming a pinned role address declares no role here: nothing is read, and the slot is known by its pool" do
    Given
    references = CannedAddresses.new({})
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "ai-flow:agent", repo_given: false, confined_as: "ai-agent",
      dev_version: "1.0.0", role_address: Dev::RunnerRole::Address.parse("ai-flow:agent"), role_ref: "1.3.0",
    )

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration, remote: true)

    Then
    roles == {}
    references.asked == []
  end

  test "a recorded checkout speaks first for a name its record's address also names: the address is not read" do
    Given "a record from the referencing checkout, its address the one the reference aliases"
    root = checkout(DEV_YML, version: "3.4.1", pins: [AI_FLOW_AT_1X])
    references = CannedAddresses.new("agent" => ADDRESSED_AGENT)
    registration = Dev::SlotRegistration.new(
      checkout: root.to_s, repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false, confined_as: "ai-agent",
      dev_version: "1.0.0", role_address: AGENT_ADDRESS, role_ref: "v1",
    )

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration, remote: true)

    Then
    roles.keys == %w[ue-farm agent]
    references.asked == ["d3mlabs/ai-flow:agent@v1"]
  end

  test "with remote: false GitHub is not read — the references and the record's address are left out, the checkout's declarations alone (what --check holds slots against)" do
    Given
    root = checkout(DEV_YML, version: "3.4.1")
    references = CannedAddresses.new({})
    registration = Dev::SlotRegistration.new(
      checkout: root.to_s, repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false, confined_as: "ai-agent",
      dev_version: "1.0.0", role_address: AGENT_ADDRESS, role_ref: "v1",
    )

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration, remote: false)

    Then
    roles.keys == ["ue-farm"]
    references.asked == []
  end

  test "no roles — #{what}" do
    Expect
    Dev::Cli::RecordedRoleLoader.new(role_address_loader: CannedAddresses.new({})).roles_of(registration(checkout: checkout_path.call(self), repo: "d3mlabs/x"), remote: true) == {}

    Where
    what                                     | checkout_path
    "a record from outside any checkout"     | ->(_test) {}
    "a checkout that is gone"                | ->(test) { File.join(test.tmp, "gone") }
    "a checkout without a dev.yml"           | ->(test) { test.tmp }
    "a dev.yml declaring no runner_roles"    | ->(test) { test.checkout("name: x\n", version: nil).to_s }
  end

  # A checkout on disk: its dev.yml, its VERSION when given, its lock
  # when given pins. Public: a Where row stands one through the test.
  def checkout(dev_yml, version:, pins: nil)
    root = Pathname.new(Dir.mktmpdir(nil, @tmp))
    root.join("dev.yml").write(dev_yml)
    root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME).write("#{version}\n") if version
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new(pins)) if pins
    root
  end

  private

  def registration(checkout:, repo:)
    Dev::SlotRegistration.new(checkout: checkout, repo: repo, org: false, role: "ue-farm", repo_given: false, confined_as: "ue-builder", dev_version: "1.0.0")
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "tmpdir"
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

  class << self
    # A checkout on disk at +root+, the caller's dir: its dev.yml, its
    # VERSION when given, its lock when given pins.
    def checkout(root, dev_yml, version:, pins: nil)
      root.join("dev.yml").write(dev_yml)
      root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME).write("#{version}\n") if version
      Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new(pins)) if pins
      root
    end
  end

  test "the roles a recorded checkout declares bind to the record's repo at the checkout's series; its references are read at the addresses they alias, at the series its lock pins each project at, as the declaring projects' own roles" do
    Given "a checkout at 3.4.1 declaring ue-farm and referencing agent, locked on ai-flow 1.x; a record of a register run from it"
    root = Pathname(Dir.mktmpdir("recorded-role-loader-"))
    checkout(root, DEV_YML, version: "3.4.1", pins: [AI_FLOW_AT_1X])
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

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a recorded checkout #{what} reads its references at the declaring projects' own series tags" do
    Given
    root = Pathname(Dir.mktmpdir("recorded-role-loader-"))
    checkout(root, DEV_YML, version: "3.4.1", pins: pins)
    references = CannedAddresses.new("agent" => ADDRESSED_AGENT)

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration(checkout: root.to_s, repo: "d3mlabs/cellbound-3d"), remote: true)

    Then
    roles.fetch("agent") == AI_FLOW_AGENT
    references.asked == ["d3mlabs/ai-flow:agent"]

    Cleanup
    FileUtils.rm_rf(root)

    Where
    what                                  | pins
    "with no lock"                        | nil
    "whose lock pins nothing from ai-flow" | []
  end

  # plans#95: a slot registered by address, from no checkout, keeps the
  # address and the ref on its record; status holds it against the
  # declaration read there, wherever it runs.
  test "a record naming a role address is read there, at the ref the record keeps — #{what}" do
    Given "the record's checkout, #{what}, under a scratch dir"
    scratch = Pathname(Dir.mktmpdir("recorded-role-loader-"))
    checkout_path = checkout_in.call(scratch)
    references = CannedAddresses.new("agent" => ADDRESSED_AGENT)
    registration = Dev::SlotRegistration.new(
      checkout: checkout_path, repo: "d3mlabs/ai-flow", org: true, role: "d3mlabs/ai-flow:agent", repo_given: false, confined_as: "ai-agent",
      dev_version: "1.0.0", role_address: AGENT_ADDRESS, role_ref: ref,
    )

    When
    roles = Dev::Cli::RecordedRoleLoader.new(role_address_loader: references).roles_of(registration, remote: true)

    Then
    roles == { "agent" => AI_FLOW_AGENT }
    references.asked == [asked]

    Cleanup
    FileUtils.rm_rf(scratch)

    Where
    what                                 | checkout_in                                                              | ref  | asked
    "from no checkout, at the series"    | ->(_scratch) { nil }                                                     | "v2" | "d3mlabs/ai-flow:agent@v2"
    "from no checkout, from the tree"    | ->(_scratch) { nil }                                                     | nil  | "d3mlabs/ai-flow:agent"
    "from a checkout declaring no roles" | ->(scratch) { checkout(scratch, "name: x\n", version: nil).to_s }        | "v2" | "d3mlabs/ai-flow:agent@v2"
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
    root = Pathname(Dir.mktmpdir("recorded-role-loader-"))
    checkout(root, DEV_YML, version: "3.4.1", pins: [AI_FLOW_AT_1X])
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

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "with remote: false GitHub is not read — the references and the record's address are left out, the checkout's declarations alone (what --check holds slots against)" do
    Given
    root = Pathname(Dir.mktmpdir("recorded-role-loader-"))
    checkout(root, DEV_YML, version: "3.4.1")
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

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "no roles — #{what}" do
    Given "the record's checkout, #{what}, under a scratch dir"
    scratch = Pathname(Dir.mktmpdir("recorded-role-loader-"))
    checkout_path = checkout_in.call(scratch)

    Expect
    Dev::Cli::RecordedRoleLoader.new(role_address_loader: CannedAddresses.new({})).roles_of(registration(checkout: checkout_path, repo: "d3mlabs/x"), remote: true) == {}

    Cleanup
    FileUtils.rm_rf(scratch)

    Where
    what                                     | checkout_in
    "a record from outside any checkout"     | ->(_scratch) { nil }
    "a checkout that is gone"                | ->(scratch) { scratch.join("gone").to_s }
    "a checkout without a dev.yml"           | ->(scratch) { scratch.to_s }
    "a dev.yml declaring no runner_roles"    | ->(scratch) { checkout(scratch, "name: x\n", version: nil).to_s }
  end

  private

  def checkout(root, dev_yml, version:, pins: nil)
    self.class.checkout(root, dev_yml, version: version, pins: pins)
  end

  def registration(checkout:, repo:)
    Dev::SlotRegistration.new(checkout: checkout, repo: repo, org: false, role: "ue-farm", repo_given: false, confined_as: "ue-builder", dev_version: "1.0.0")
  end
end

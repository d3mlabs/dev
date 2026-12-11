# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/recorded_role_loader"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/runner_role"
require "dev/slot_registration"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RecordedRoleLoaderTest < Minitest::Test
  # A referenced-role reader that answers from a table and records what it
  # was asked (the GitHub read ReferencedRoleLoader makes).
  class CannedReferences
    attr_reader :asked

    def initialize(answers)
      @answers = answers
      @asked = []
    end

    def load(reference, pins)
      @asked << [reference.name, reference.declaring_repo, pins]
      @answers.fetch(reference.name)
    end
  end

  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  AI_FLOW_PIN = Dev::Deps::Dependency.new(
    name: "ai-flow", integration: :gh, group: :app, version: "2.4.1", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" },
  )
  REFERENCED_AGENT = Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, job_identity: "ai-agent").as_referenced
  DEV_YML = <<~YAML
    name: cellbound-3d
    runner_roles:
      ue-farm:
        labels: [ue, gpu]
        group: ue-farm
        workflows: [.github/workflows/build.yml]
        job_identity: ue-builder
      agent:
        from: d3mlabs/ai-flow
  YAML

  class << self
    # A checkout on disk: its dev.yml, its VERSION when given, its lock when pins are.
    def checkout(dev_yml, version:, pins:)
      root = Pathname.new(Dir.mktmpdir)
      root.join("dev.yml").write(dev_yml)
      root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME).write("#{version}\n") if version
      Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new(pins)) unless pins.empty?
      root
    end
  end

  test "the roles a recorded checkout declares bind to the record's repo at the checkout's series; its references resolve over the checkout's lock" do
    Given "a checkout at 3.4.1 declaring ue-farm and referencing agent, its lock pinning ai-flow; a record of a register run from it"
    root = checkout(DEV_YML, version: "3.4.1", pins: [AI_FLOW_PIN])
    registration = registration(checkout: root.to_s, repo: "d3mlabs/cellbound-3d")
    references = CannedReferences.new("agent" => REFERENCED_AGENT)

    When
    roles = Dev::Cli::RecordedRoleLoader.new(referenced_role_loader: references).roles_of(registration, references: true)

    Then "the declaration is bound as the record's repo spells it — gh not asked — and the reference as the lock pins it"
    roles.keys == %w[ue-farm agent]
    roles.fetch("ue-farm").group.workflows == ["d3mlabs/cellbound-3d/.github/workflows/build.yml@refs/tags/v3"]
    roles.fetch("ue-farm").job_identity == "ue-builder"
    roles.fetch("agent") == REFERENCED_AGENT
    references.asked == [["agent", "d3mlabs/ai-flow", [AI_FLOW_PIN]]]
  end

  test "with references: false the references are left out and GitHub is not read — the declarations alone (what --check holds slots against)" do
    Given
    root = checkout(DEV_YML, version: "3.4.1", pins: [AI_FLOW_PIN])
    references = CannedReferences.new({})

    When
    roles = Dev::Cli::RecordedRoleLoader.new(referenced_role_loader: references).roles_of(registration(checkout: root.to_s, repo: "d3mlabs/cellbound-3d"), references: false)

    Then
    roles.keys == ["ue-farm"]
    references.asked == []
  end

  test "no roles — #{what}" do
    Expect
    Dev::Cli::RecordedRoleLoader.new(referenced_role_loader: CannedReferences.new({})).roles_of(registration(checkout: checkout_path, repo: "d3mlabs/x"), references: true) == {}

    Where
    what                                     | checkout_path
    "a record from outside any checkout"     | nil
    "a checkout that is gone"                | File.join(Dir.mktmpdir, "gone")
    "a checkout without a dev.yml"           | Dir.mktmpdir
    "a dev.yml declaring no runner_roles"    | checkout("name: x\n", version: nil, pins: []).to_s
  end

  private

  def checkout(dev_yml, version:, pins:)
    self.class.checkout(dev_yml, version: version, pins: pins)
  end

  def registration(checkout:, repo:)
    Dev::SlotRegistration.new(checkout: checkout, repo: repo, org: false, role: "ue-farm", repo_given: false, job_identity: "ue-builder", dev_version: "1.0.0")
  end
end

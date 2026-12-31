# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/runs_on_lint"
require "fileutils"
require "pathname"
require "support/fake_gh"
require "support/table_role_declarations"
require "tmpdir"

# An adopter's `runs-on` against its owner's fleet (dev#1085): a fixture
# under `acme/` reads `acme/fleet` and nowhere else; a label no pool
# serves fails naming the fleet and the pool to ask for, one served
# passes, a repo in no fleet is a notice.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::RunsOnLintTest < Minitest::Test
  LINT = Dev::Fleet::RunsOnLint
  REPO = "acme/widgets"
  FLEET = "acme/fleet"
  DEPLOYMENTS = "repos/acme/fleet/deployments?environment=runners&per_page=1"
  AI_COMMANDS = "acme/ai-flow/.github/workflows/ai-commands.yml@v1"
  CI = Pathname(".github/workflows/ci.yml")

  def setup
    @root = Pathname(Dir.mktmpdir("runs-on-lint-"))
    @gh = FakeGh.new
    @roles = TableRoleDeclarations.new("acme/ai-flow@v1" => { "agent" => ["ai-ask", "ai-edit"] })
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def write_workflow(name, text)
    dir = @root / ".github/workflows"
    dir.mkpath
    (dir / name).write(text)
  end

  # acme/fleet's latest deploy: the agent pool reaching `repos`, a lane of
  # acme/widgets carrying `lane`, and an open pool of the org.
  def deployed(agent_repos: [REPO], lane: "widgets")
    pools = {
      "acme:ai-flow:agent" => { "labels" => ["ai-ask", "ai-edit"], "visibility" => "selected", "repos" => agent_repos },
      "acme/widgets:build-host" => { "labels" => [lane], "visibility" => "selected", "repos" => [REPO] },
      "acme:gpu:ue" => { "labels" => ["ue", "gpu"], "visibility" => "all", "repos" => [] },
    }
    facts = { "fleet" => FLEET, "generation" => "2.4.0", "pools" => pools }
    payload = { "schema" => 1, "track" => "live", "builds" => [{ "build" => "fleet", "build_id" => "2.4.0+abc1234" }], "receipt" => facts }
    @gh.answers(["api", DEPLOYMENTS], with: [{ "id" => 7, "ref" => "v2.4.0", "payload" => payload }])
  end

  def lint
    LINT.new(
      demands: Dev::Fleet::WorkflowDemands.new(root: @root, roles: @roles),
      inventories: Dev::Fleet::InventoryReader.new(gh: @gh),
    )
  end

  # The pool of the fleet the report was held against.
  def pool(id)
    @report.inventory.pools.find { |candidate| candidate.id.to_s == id }
  end

  test "every demand served passes: a lane's label, an org pool's labels through a reusable workflow's role, an open pool's, and self-hosted alone" do
    Given
    deployed
    write_workflow("ci.yml", <<~YAML)
      on: push
      jobs:
        lane:
          runs-on: [self-hosted, widgets]
        render:
          runs-on: [self-hosted, UE, gpu]
        any:
          runs-on: self-hosted
        agent:
          uses: #{AI_COMMANDS}
    YAML

    When
    @report = lint.check(repo: REPO)
    @report.assert_served!

    Then "the fleet read as acme's, the verdicts in workflow order, the lines naming the pool"
    @gh.paths == [DEPLOYMENTS]
    @report.notice.nil?
    @report.inventory.to_s == "acme/fleet@2.4.0"
    @report.unserved == []
    @report.verdicts.first == LINT::Served.new(
      demand: Dev::Fleet::WorkflowDemands::Demand.new(workflow: CI, job: "lane", labels: ["widgets"], via: nil), pools: [pool("acme/widgets:build-host")],
    )
    @report.verdicts.map(&:class).uniq == [LINT::Served]
    @report.verdicts.map(&:line) == [
      "{{v}} .github/workflows/ci.yml: job lane — `widgets` on acme/widgets:build-host",
      "{{v}} .github/workflows/ci.yml: job render — `UE` + `gpu` on acme:gpu:ue",
      "{{v}} .github/workflows/ci.yml: job any — self-hosted alone, any slot on acme/widgets:build-host, acme:ai-flow:agent, acme:gpu:ue",
      "{{v}} .github/workflows/ci.yml: job agent (#{AI_COMMANDS}, role agent) — `ai-ask` + `ai-edit` on acme:ai-flow:agent",
    ]
  end

  test "a label carried by a pool whose repos lack the repo fails naming the fleet and that pool; one no pool carries names the fleet alone" do
    Given "the agent pool selects acme/plans, not acme/widgets"
    deployed(agent_repos: ["acme/plans"])
    write_workflow("ci.yml", <<~YAML)
      on: push
      jobs:
        agent:
          uses: #{AI_COMMANDS}
        lane:
          runs-on: [self-hosted, widgets]
        farm:
          runs-on: [self-hosted, ue, blender]
    YAML

    When
    @report = lint.check(repo: REPO)
    @report.assert_served!

    Then
    e = raises LINT::UnservedDemandError
    e.message.start_with?("acme/widgets's workflows ask for what no pool reaching it serves: .github/workflows/ci.yml: job agent (")
    e.message.include?("ask acme/fleet to add acme/widgets to the pool's `repos:`; .github/workflows/ci.yml: job farm: no pool of acme/fleet carries `ue` + `blender`")
    @report.verdicts.map(&:class) == [LINT::Unserved, LINT::Served, LINT::Unserved]
    @report.unserved.map(&:candidates) == [[pool("acme:ai-flow:agent")], []]
    @report.verdicts.last == LINT::Unserved.new(
      demand: Dev::Fleet::WorkflowDemands::Demand.new(workflow: CI, job: "farm", labels: ["ue", "blender"], via: nil), repo: REPO, fleet: FLEET, candidates: [],
    )
    @report.verdicts.first.line ==
      "{{x}} .github/workflows/ci.yml: job agent (#{AI_COMMANDS}, role agent) — `ai-ask` + `ai-edit` is carried by pool acme:ai-flow:agent of acme/fleet, " \
        "which takes no job of acme/widgets — ask acme/fleet to add acme/widgets to the pool's `repos:`"
    @report.verdicts.last.line == "{{x}} .github/workflows/ci.yml: job farm — no pool of acme/fleet carries `ue` + `blender` — ask acme/fleet for one"
  end

  test "a repo no pool reaches asking self-hosted alone fails naming the fleet and the pools to be added to" do
    Given "another repo of acme: the lane and the agent pool are not its; the open pool was retired"
    pools = {
      "acme:ai-flow:agent" => { "labels" => ["ai-ask"], "visibility" => "selected", "repos" => ["acme/plans"] },
    }
    facts = { "fleet" => FLEET, "generation" => "2.4.0", "pools" => pools }
    payload = { "schema" => 1, "track" => "live", "builds" => [], "receipt" => facts }
    @gh.answers(["api", DEPLOYMENTS], with: [{ "id" => 7, "ref" => "v2.4.0", "payload" => payload }])
    write_workflow("ci.yml", "on: push\njobs:\n  any:\n    runs-on: self-hosted\n")

    When
    @report = lint.check(repo: "acme/other")

    Then
    @report.verdicts.map(&:line) == [
      "{{x}} .github/workflows/ci.yml: job any — self-hosted alone, and no pool of acme/fleet takes a job of acme/other — " \
        "ask acme/fleet to add acme/other to a pool's `repos:` (pool acme:ai-flow:agent)",
    ]
  end

  test "a demand whose labels are decided at run time is reported, not judged" do
    Given
    deployed
    write_workflow("ci.yml", "on: push\njobs:\n  build:\n    runs-on: [self-hosted, \"${{ matrix.lane }}\"]\n")

    When
    @report = lint.check(repo: REPO)
    @report.assert_served!

    Then
    @report.verdicts == [LINT::Dynamic.new(demand: Dev::Fleet::WorkflowDemands::Demand.new(workflow: CI, job: "build", labels: ["${{ matrix.lane }}"], via: nil))]
    @report.verdicts.first.line == "{{?}} .github/workflows/ci.yml: job build — labels decided at run time (${{ matrix.lane }}); not checked"
  end

  test "a repo in no fleet — #{why} — is a notice, not a failure, and the workflows are not read" do
    Given
    answer.call(@gh)
    write_workflow("ci.yml", "on: push\njobs:\n  farm:\n    runs-on: [self-hosted, nothing-serves-this]\n")

    When
    @report = lint.check(repo: REPO)
    @report.assert_served!

    Then
    @report.inventory.nil?
    @report.verdicts == []
    @report.notice == notice
    @roles.asked == []

    Where
    why | answer | notice
    "its owner has no fleet repo" | ->(gh) { gh.refuses(["api", DEPLOYMENTS], with: "gh: Not Found (HTTP 404)") } | "acme/widgets is in no fleet: its owner has no acme/fleet this login can see; nothing to hold its workflows against"
    "its fleet never deployed" | ->(gh) { gh.answers(["api", DEPLOYMENTS], with: []) } | "acme/widgets is in no fleet: acme/fleet has not deployed its runners; nothing to hold its workflows against"
  end

  test "a reading the forge refuses, and a workflow dev cannot read, bubble as their own errors" do
    Given
    @gh.refuses(["api", DEPLOYMENTS], with: "gh: Bad credentials (HTTP 401)")

    When
    lint.check(repo: REPO)

    Then
    raises Dev::Fleet::InventoryReader::ApiError
  end
end

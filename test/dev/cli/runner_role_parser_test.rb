# typed: false
# frozen_string_literal: true

require "test_helper"
require "stringio"
require "yaml"
require "dev/cli/runner_role_parser"
require "dev/runner_group_contract"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RunnerRoleParserTest < Minitest::Test
  # --- declarations ------------------------------------------------------------

  test "labels alone declare a repo's own role" do
    When
    entries = build_parser.parse_all(yaml("ue-farm:\n  labels: [ue, gpu]"))

    Then
    entries == { "ue-farm" => Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu]) }
  end

  test "a declaration named after dev's #{builtin} builtin is a declared role like any other: the name tells nothing apart" do
    When
    entries = build_parser.parse_all(yaml(body))

    Then
    entries == { name => declaration }

    Where
    builtin      | name         | body                                             | declaration
    "build host" | "build-host" | "build-host:\n  labels: [x]"                     | Dev::RunnerRole::Declaration.new(name: "build-host", labels: ["x"])
    "agent"      | "agent"      | "agent:\n  labels: [ai-build]\n  confined: true" | Dev::RunnerRole::Declaration.new(name: "agent", labels: ["ai-build"], confinement: Dev::RunnerRole::Confinement::CONFINED)
  end

  test "a declaration carries its group (a bare name) and its confinement, and says nothing on err" do
    Given
    err = StringIO.new

    When
    entries = build_parser(err: err).parse_all(yaml(<<~YAML))
      reviewer:
        labels: [ai-ask, ai-edit]
        group: ai-flow
        confined: true
    YAML

    Then
    entries == {
      "reviewer" => Dev::RunnerRole::Declaration.new(
        name: "reviewer", labels: %w[ai-ask ai-edit], group: "ai-flow", visibility: "selected", confinement: Dev::RunnerRole::Confinement::CONFINED,
      ),
    }
    err.string.empty?
  end

  test "a group as a mapping carries its visibility" do
    When
    declaration = build_parser.parse_all(yaml(<<~YAML)).fetch("orchestrator")
      orchestrator:
        labels: [ai-orchestrator]
        group: { name: ai-orchestrator, visibility: all }
    YAML

    Then
    declaration.group == "ai-orchestrator"
    declaration.visibility == "all"
    declaration.confinement == Dev::RunnerRole::Confinement::NONE
  end

  test "a group without workflows is a role in a group the fleet pins: nothing to refuse" do
    When
    declaration = build_parser.parse_all(yaml("farm:\n  labels: [ue]\n  group: ue-hosted")).fetch("farm")

    Then
    declaration.group == "ue-hosted"
    declaration.bind(repo: "d3mlabs/cellbound-3d", version: nil).group == Dev::RunnerGroupContract.new(name: "ue-hosted")
  end

  # --- `workflows:`, read as nothing for one release (plans#105, dev#1218) ----

  test "a declaration carrying `workflows:` (#{what}) is read without it, under a notice on err naming the pools file" do
    Given
    err = StringIO.new

    When
    declaration = build_parser(err: err).parse_all(yaml("reviewer:\n  labels: [ai-ask]\n  #{body}")).fetch("reviewer")

    Then "the key pins nothing: the declaration is the same as without it"
    declaration == Dev::RunnerRole::Declaration.new(name: "reviewer", labels: ["ai-ask"], group: group)
    err.string == "dev: runner role 'reviewer' declares `workflows:`, which pins nothing — which workflows may use a group's runners is " \
      "the group owner's, declared in the fleet repo's pools file (`workflows:` under the group key, plans#105); the key is " \
      "ignored for one release — delete it\n"

    Where
    what                    | body                                                               | group
    "a list, with a group"  | "group: ai-flow\n  workflows: [.github/workflows/ai-commands.yml]" | "ai-flow"
    "a list, no group"      | "workflows: [.github/workflows/ai-commands.yml]"                   | nil
    "not even a list"       | "workflows: .github/workflows/ai-commands.yml"                     | nil
    "a path anywhere"       | "workflows: [ci/x.yml]"                                            | nil
  end

  test "the notice is per declaration carrying the key: one role's key says nothing of another's" do
    Given
    err = StringIO.new

    When
    build_parser(err: err).parse_all(yaml("reviewer:\n  labels: [a]\n  workflows: [.github/workflows/a.yml]\nfarm:\n  labels: [ue]"))

    Then
    err.string.lines.length == 1
    err.string.start_with?("dev: runner role 'reviewer' declares `workflows:`")
  end

  test "the notice goes to the process's stderr unless told otherwise" do
    Expect
    Dev::Cli::RunnerRoleParser.new == Dev::Cli::RunnerRoleParser.new(err: $stderr)
    Dev::Cli::RunnerRoleParser.new != Dev::Cli::RunnerRoleParser.new(err: StringIO.new)
  end

  # --- confinement (plans#95) ------------------------------------------------------

  test "confined: #{spelled} reads as #{what}" do
    Expect
    build_parser.parse_all(yaml("farm:\n  labels: [ue]\n  #{spelled}")).fetch("farm").confinement == confinement

    Where
    what          | spelled            | confinement
    "unconfined"  | ""                 | Dev::RunnerRole::Confinement::NONE
    "unconfined"  | "confined: false"  | Dev::RunnerRole::Confinement::NONE
    "confined"    | "confined: true"   | Dev::RunnerRole::Confinement::CONFINED
  end

  # dev#1042: the one-release read of `job_identity: ai-agent` is gone. The
  # key is refused by name whatever it says — read as nothing, a confined
  # role would register unconfined — naming the rule and the key to declare.
  test "the retired job_identity: is refused naming confined: true — #{what}" do
    When
    build_parser.parse_all(yaml("farm:\n  labels: [ue]\n  #{body}"))

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?("`farm` declares `job_identity:`, a retired key")
    error.message.include?("the confined identity is `ai-agent` on every host")
    error.message.include?("declare `confined: true` instead")

    Where
    what                              | body
    "the rule's own user"             | "job_identity: ai-agent"
    "another user"                    | "job_identity: ue-builder"
    "not a user name"                 | "job_identity: [a]"
    "beside confined:"                | "confined: true\n  job_identity: ai-agent"
  end

  test "an absent or non-mapping block is no roles" do
    Expect
    build_parser.parse_all(nil) == {}
    build_parser.parse_all([]) == {}
    build_parser.parse_all("agent") == {}
  end

  # --- references ----------------------------------------------------------------

  test "from: alone references another project's declaration of the same name" do
    When
    entries = build_parser.parse_all(yaml("agent:\n  from: d3mlabs/ai-flow"))

    Then
    entries == { "agent" => Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow") }
  end

  test "a block mixes declarations and references, each in its own shape" do
    When
    entries = build_parser.parse_all(yaml(<<~YAML))
      agent:
        from: d3mlabs/ai-flow
      ue-farm:
        labels: [ue, gpu]
    YAML

    Then
    entries.keys == %w[agent ue-farm]
    entries.fetch("agent").is_a?(Dev::RunnerRole::Reference)
    entries.fetch("ue-farm").is_a?(Dev::RunnerRole::Declaration)
  end

  test "from: beside #{other} is refused naming the key — a reference borrows its shape as declared" do
    When
    build_parser.parse_all(yaml("agent:\n  from: d3mlabs/ai-flow\n  #{body}"))

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?("`agent` references another project's declaration (`from:`) and also declares `#{other}`")
    error.message.include?("drop `from:` to declare the role here, or `#{other}` to reference it")

    Where
    other          | body
    "labels"       | "labels: [ai-ask]"
    "group"        | "group: ai-flow"
    "confined"     | "confined: true"
    "job_identity" | "job_identity: ai-agent"
    "workflows"    | "workflows: [.github/workflows/x.yml]"
  end

  test "from: beside two other keys names both" do
    When
    build_parser.parse_all(yaml("agent:\n  from: d3mlabs/ai-flow\n  labels: [a]\n  group: g"))

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?("also declares `labels`, `group`")
  end

  test "from: that is #{fault} is refused" do
    When
    build_parser.parse_all(yaml("agent:\n  from: #{value}"))

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?("`agent`")
    error.message.include?(fragment)

    Where
    fault                  | value                      | fragment
    "empty"                | "''"                       | "needs `from:` as the declaring project's owner/repo"
    "not a string"         | "[d3mlabs, ai-flow]"       | "needs `from:` as the declaring project's owner/repo"
    "a bare name"          | "ai-flow"                  | "is not an owner/repo"
    "a URL"                | "https://github.com/a/b"   | "is not an owner/repo"
  end

  # --- refusals shared by every shape ------------------------------------------

  test "a declaration that is #{fault} is refused" do
    When
    build_parser.parse_all(yaml(body))

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?(name)
    error.message.include?(fragment)

    Where
    fault                                   | name         | fragment                        | body
    "without labels"                        | "farm"       | "needs a `labels:` list"        | "farm: {}"
    "with labels not a list"                | "farm"       | "needs a `labels:` list"        | "farm:\n  labels: ue"
    "not a mapping"                         | "farm"       | "needs a mapping"               | "farm: ue"
    "a group that is neither name nor map"  | "farm"       | "neither a name nor"            | "farm:\n  labels: [ue]\n  group: [x]"
    "a group with an unknown visibility"    | "farm"       | "one of selected | all"         | "farm:\n  labels: [ue]\n  group: { name: g, visibility: public }"
    "the retired job_identity key"          | "farm"       | "a retired key"                 | "farm:\n  labels: [ue]\n  job_identity: ai-agent"
    "confined: not a boolean"               | "farm"       | "not true or false"             | "farm:\n  labels: [ue]\n  confined: ai-agent"
  end

  private

  def build_parser(err: StringIO.new)
    Dev::Cli::RunnerRoleParser.new(err: err)
  end

  # The `runner_roles:` block as YAML hands it to the parser.
  def yaml(text)
    YAML.safe_load(text)
  end
end

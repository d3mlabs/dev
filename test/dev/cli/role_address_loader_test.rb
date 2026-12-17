# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/role_address_loader"
require "dev/runner_role"
require "dev/runner_setup"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RoleAddressLoaderTest < Minitest::Test
  # A gh that answers each argv from a table and records what it was asked:
  # the Executor seam, nothing spawned.
  class CannedGh < Dev::RunnerSetup::Executor
    attr_reader :calls

    def initialize(answers)
      super()
      @answers = answers
      @calls = []
    end

    def capture(*argv, chdir: nil, stdin: nil)
      @calls << argv
      @answers.fetch(argv)
    end
  end

  AGENT_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  AGENT = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  AGENT_AT_MAIN = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent@main")
  ORCHESTRATOR = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:orchestrator")
  AI_FLOW_DEV_YML = <<~YAML
    name: ai-flow
    runner_roles:
      agent:
        labels: [ai-ask, ai-edit, ai-split, ai-build, ai-learn]
        group: ai-flow
        workflows: [.github/workflows/ai-commands.yml, .github/workflows/origin-firing.yml]
        job_identity: ai-agent
      orchestrator:
        labels: [ai-orchestrator]
        group: { name: ai-orchestrator, visibility: all }
        workflows: [.github/workflows/ai-commands.yml]
    commands:
      build:
        run: ./bin/build.sh
  YAML

  class << self
    # The gh read of a file in ai-flow at a ref (none: the default branch).
    def read_of(path, ref: nil)
      at = ref ? ["-f", "ref=#{ref}"] : []
      ["gh", "api", "-X", "GET", "-H", "Accept: application/vnd.github.raw", *at, "repos/d3mlabs/ai-flow/contents/#{path}"].freeze
    end
  end

  # gh's answer when the file is there, and when it is not (or the repo is
  # not visible): what Executor#capture returns.
  FOUND = ->(text) { [text, "", true] }
  MISSING = ["", "gh: Not Found (HTTP 404)", false].freeze

  def found(text)
    FOUND.call(text)
  end

  def missing
    MISSING
  end

  VERSION_AT_HEAD = read_of("VERSION")
  DEV_YML_AT_V2 = read_of("dev.yml", ref: "v2")
  VERSION_AT_MAIN = read_of("VERSION", ref: "main")
  DEV_YML_AT_MAIN = read_of("dev.yml", ref: "main")

  test "an address with no ref is read at the project's series tag: VERSION on the default branch names the series, dev.yml is read at v<major>" do
    Given "ai-flow at 2.4.1 on main, its dev.yml at v2"
    gh = CannedGh.new(VERSION_AT_HEAD => found("2.4.1\n"), DEV_YML_AT_V2 => found(AI_FLOW_DEV_YML))

    When
    read = build_loader(gh).load(AGENT)

    Then "the declaration as stated there, the ref read and the version the pins' series is taken from"
    read.address == AGENT
    read.ref == "v2"
    read.version == "2.4.1"
    read.declaration.labels == AGENT_LABELS
    read.declaration.job_identity == "ai-agent"
    read.bind.declared?
    read.bind.group.workflows == %w[
      d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2
      d3mlabs/ai-flow/.github/workflows/origin-firing.yml@refs/tags/v2
    ]
    read.as_referenced.referenced?
    read.as_referenced.group.nil?
    gh.calls == [VERSION_AT_HEAD, DEV_YML_AT_V2]
  end

  test "an address naming a ref is read there — VERSION and dev.yml both — for an unreleased declaration" do
    Given "ai-flow's main at 3.0.0, not yet released"
    gh = CannedGh.new(VERSION_AT_MAIN => found("3.0.0\n"), DEV_YML_AT_MAIN => found(AI_FLOW_DEV_YML))

    When
    read = build_loader(gh).load(AGENT_AT_MAIN)

    Then "the pins name the series main is at"
    read.address == AGENT_AT_MAIN
    read.ref == "main"
    read.version == "3.0.0"
    read.bind.group.workflows.all? { |pin| pin.end_with?("@refs/tags/v3") }
    gh.calls == [VERSION_AT_MAIN, DEV_YML_AT_MAIN]
  end

  test "each file is read once per loader: two roles of one project, asked twice over, cost two gh reads" do
    Given
    gh = CannedGh.new(VERSION_AT_HEAD => found("2.4.1\n"), DEV_YML_AT_V2 => found(AI_FLOW_DEV_YML))
    loader = build_loader(gh)

    When
    agent = loader.load(AGENT)
    orchestrator = loader.load(ORCHESTRATOR)
    again = loader.load(AGENT)

    Then
    agent == again
    orchestrator.declaration.name == "orchestrator"
    orchestrator.ref == "v2"
    gh.calls == [VERSION_AT_HEAD, DEV_YML_AT_V2]
  end

  test "a project with no VERSION on its default branch has no series tag: refused naming the @ref spelling, dev.yml not read" do
    Given
    gh = CannedGh.new(VERSION_AT_HEAD => missing)

    When
    build_loader(gh).load(AGENT)

    Then
    error = raises Dev::Cli::RoleAddressLoader::NoSeriesError
    error.message.include?("d3mlabs/ai-flow keeps no VERSION on its default branch")
    error.message.include?("no series tag to read runner role 'agent' at — name the ref: d3mlabs/ai-flow:agent@<ref>")
    gh.calls == [VERSION_AT_HEAD]
  end

  test "a VERSION that is not major.minor.patch names no series: refused the same way" do
    Given
    gh = CannedGh.new(VERSION_AT_HEAD => found("2.4\n"))

    When
    build_loader(gh).load(AGENT)

    Then
    error = raises Dev::Cli::RoleAddressLoader::NoSeriesError
    error.message.include?("names no series")
    error.message.include?("name the ref: d3mlabs/ai-flow:agent@<ref>")
  end

  test "a series tag the project has not released yet (dev.yml missing at v<major>) is refused naming the tag and the @ref way" do
    Given "main at 3.0.0 with no v3 release"
    gh = CannedGh.new(VERSION_AT_HEAD => found("3.0.0\n"), self.class.read_of("dev.yml", ref: "v3") => missing)

    When
    build_loader(gh).load(AGENT)

    Then
    error = raises Dev::Cli::RoleAddressLoader::QueryError
    error.message.include?("d3mlabs/ai-flow has no dev.yml at its series tag v3")
    error.message.include?("read by ref (d3mlabs/ai-flow:agent@main)")
  end

  test "a named ref with no dev.yml (or a repo not visible) is refused naming the repo, the file and the ref; a missing VERSION there is no refusal" do
    Given
    gh = CannedGh.new(VERSION_AT_MAIN => missing, DEV_YML_AT_MAIN => missing)

    When
    build_loader(gh).load(AGENT_AT_MAIN)

    Then
    error = raises Dev::Cli::RoleAddressLoader::QueryError
    error.message == "d3mlabs/ai-flow has no dev.yml at main, or the repo is not visible to this gh login"
  end

  test "a named ref whose project keeps no VERSION reads a role that pins nothing; one that pins is refused at bind, as from a checkout" do
    Given
    dev_yml = <<~YAML
      runner_roles:
        farm:
          labels: [ue]
        agent:
          labels: [ai-ask]
          group: ai-flow
          workflows: [.github/workflows/ai-commands.yml]
    YAML
    gh = CannedGh.new(VERSION_AT_MAIN => missing, DEV_YML_AT_MAIN => found(dev_yml))
    loader = build_loader(gh)

    When
    farm = loader.load(Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:farm@main"))
    agent = loader.load(AGENT_AT_MAIN)

    Then "the VERSION's absence is remembered like a read: two roles cost two gh reads"
    farm.version.nil?
    farm.bind.labels == ["ue"]
    error = assert_raises(Dev::RunnerRole::DeclarationError) { agent.bind }
    error.message.include?("keeps no VERSION")
    gh.calls == [VERSION_AT_MAIN, DEV_YML_AT_MAIN]
  end

  test "any other gh failure — #{what} — is refused with gh's reason" do
    Given
    gh = CannedGh.new(answers)

    When
    build_loader(gh).load(AGENT)

    Then
    error = raises Dev::Cli::RoleAddressLoader::QueryError
    error.message == message

    Where
    what              | answers                                                                                                     | message
    "reading VERSION" | { VERSION_AT_HEAD => ["", "gh: You are not logged into any GitHub hosts\n", false] }                        | "could not read d3mlabs/ai-flow's VERSION at its default branch: gh: You are not logged into any GitHub hosts"
    "reading dev.yml" | { VERSION_AT_HEAD => FOUND.call("2.4.1\n"), DEV_YML_AT_V2 => ["", "gh: rate limited (HTTP 403)\n", false] } | "could not read d3mlabs/ai-flow's dev.yml at v2: gh: rate limited (HTTP 403)"
  end

  test "a project whose dev.yml at the ref has #{description} is refused as not declaring the role" do
    Given
    gh = CannedGh.new(VERSION_AT_HEAD => found("2.4.1\n"), DEV_YML_AT_V2 => found(dev_yml))

    When
    build_loader(gh).load(AGENT)

    Then
    error = raises Dev::Cli::RoleAddressLoader::NotDeclaredError
    error.message.include?(fragment)

    Where
    description                      | dev_yml                                                  | fragment
    "no runner_roles block"          | "name: ai-flow\ncommands: {}\n"                          | "d3mlabs/ai-flow's dev.yml at v2 declares no runner role 'agent'"
    "other roles only"               | "runner_roles:\n  farm:\n    labels: [ue]\n"             | "declares no runner role 'agent' — check the name against its `runner_roles:`"
    "a document that is not a map"   | "- agent\n"                                              | "declares no runner role 'agent'"
    "a reference to a third project" | "runner_roles:\n  agent:\n    from: d3mlabs/upstream\n"  | "references it in turn (from d3mlabs/upstream) — address the project that declares the role: d3mlabs/upstream:agent"
  end

  test "a role missing at a named ref says so of that ref: the name may be right on another" do
    Given
    gh = CannedGh.new(VERSION_AT_MAIN => found("3.0.0\n"), DEV_YML_AT_MAIN => found("runner_roles:\n  farm:\n    labels: [ue]\n"))

    When
    build_loader(gh).load(AGENT_AT_MAIN)

    Then
    error = raises Dev::Cli::RoleAddressLoader::NotDeclaredError
    error.message == "d3mlabs/ai-flow's dev.yml at main declares no runner role 'agent' — check the name against its `runner_roles:` at that ref"
  end

  test "a malformed runner_roles block in the declaring project's dev.yml surfaces as the grammar's refusal" do
    Given
    gh = CannedGh.new(VERSION_AT_HEAD => found("2.4.1\n"), DEV_YML_AT_V2 => found("runner_roles:\n  agent:\n    labels: ai-ask\n"))

    When
    build_loader(gh).load(AGENT)

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?("`agent` needs a `labels:` list")
  end

  # --- the file a read is of ------------------------------------------------

  test "a repo file is a value — repo, path, ref — keyed as one and spelled as a refusal names it: #{spelled}" do
    Given
    file = Dev::Cli::RoleAddressLoader::RepoFile.new(repo: "d3mlabs/ai-flow", path: path, ref: ref)

    Expect
    file == Dev::Cli::RoleAddressLoader::RepoFile.new(repo: "d3mlabs/ai-flow", path: path, ref: ref)
    file != Dev::Cli::RoleAddressLoader::RepoFile.new(repo: "d3mlabs/dev", path: path, ref: ref)
    file != Dev::Cli::RoleAddressLoader::RepoFile.new(repo: "d3mlabs/ai-flow", path: path, ref: "other")
    { file => 1 }.key?(Dev::Cli::RoleAddressLoader::RepoFile.new(repo: "d3mlabs/ai-flow", path: path, ref: ref))
    file.to_s == spelled
    file.api_args == api_args

    Where
    path      | ref   | spelled                                            | api_args
    "VERSION" | nil   | "d3mlabs/ai-flow's VERSION at its default branch"  | ["repos/d3mlabs/ai-flow/contents/VERSION"]
    "dev.yml" | "v2"  | "d3mlabs/ai-flow's dev.yml at v2"                  | ["-f", "ref=v2", "repos/d3mlabs/ai-flow/contents/dev.yml"]
  end

  private

  def build_loader(gh)
    Dev::Cli::RoleAddressLoader.new(executor: gh, parser: Dev::Cli::RunnerRoleParser.new)
  end
end

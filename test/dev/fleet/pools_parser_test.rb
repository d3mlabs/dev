# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/admitted_workflow"
require "dev/fleet/host"
require "dev/fleet/pool"
require "dev/fleet/pools_file"
require "dev/fleet/pools_parser"
require "dev/runner_family/id"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PoolsParserTest < Minitest::Test
  # The pools file of a fleet running ai-flow's agent in a group, dev's
  # builtin agent in another, a human-made UE build-host group, and one
  # repo's own build host.
  FLEET = <<~YAML
    d3mlabs:
      ai-flow:
        workflows:
          - ai-flow: .github/workflows/ai-commands.yml
          - dev: .github/workflows/dev-plan-body.yml
        agent:
          role: ai-flow:agent
          repos: [d3mlabs/dev, d3mlabs/plans]
          hosts: { JPSFF: 3, mac1: 1 }
        reviewer:
          role: ai-flow:reviewer
          hosts: { mac1: 1 }
      agents:
        agent:
          role: agent
          labels: [ai-build, ai-ask]
          repos: [d3mlabs/dev]
          hosts: { JPSFF: 2 }
      ue-hosted:
        build-host:
          labels: [ue-hosted, win64]
          visibility: all
          hosts: { JPSFF: 1 }
    d3mlabs/cellbound-3d:
      build-host:
        labels: [cellbound-3d]
        hosts: { JPSFF: 1 }
    hosts:
      JPSFF: { wsl_memory: 48GB }
      mac1: {}
  YAML

  # The file read as d3mlabs/fleet's: d3mlabs is the owner every scope is held against.
  def parse(text, owner: "d3mlabs")
    Dev::Fleet::PoolsParser.new.parse(text, owner: owner)
  end

  def id(text)
    Dev::RunnerFamily::Id.parse(text)
  end

  def pinned(text)
    Dev::Fleet::Pool::Role::Pinned.new(address: Dev::RunnerRole::Address.parse(text))
  end

  def builtin(name, labels)
    Dev::Fleet::Pool::Role::Builtin.new(name: name, labels: labels)
  end

  def admitted(project, path)
    Dev::Fleet::AdmittedWorkflow.new(project: project, path: path)
  end

  test "a pools file parses to its pools by id path, each group's admitted workflows, and its hosts with their facts" do
    When
    file = parse(FLEET)

    Then
    file.workflows_of(id("d3mlabs:ai-flow")) == [admitted("ai-flow", ".github/workflows/ai-commands.yml"), admitted("dev", ".github/workflows/dev-plan-body.yml")]
    file.workflows_of(id("d3mlabs:ue-hosted")) == []
    file.pools == [
      Dev::Fleet::Pool.new(
        id: id("d3mlabs:ai-flow:agent"), role: pinned("ai-flow:agent"), repos: ["d3mlabs/dev", "d3mlabs/plans"], hosts: { "JPSFF" => 3, "mac1" => 1 },
      ),
      Dev::Fleet::Pool.new(id: id("d3mlabs:ai-flow:reviewer"), role: pinned("ai-flow:reviewer"), hosts: { "mac1" => 1 }),
      Dev::Fleet::Pool.new(
        id: id("d3mlabs:agents:agent"), role: builtin("agent", ["ai-build", "ai-ask"]), repos: ["d3mlabs/dev"], hosts: { "JPSFF" => 2 },
      ),
      Dev::Fleet::Pool.new(
        id: id("d3mlabs:ue-hosted:build-host"), role: builtin("build-host", ["ue-hosted", "win64"]), visibility: "all",
        hosts: { "JPSFF" => 1 },
      ),
      Dev::Fleet::Pool.new(
        id: id("d3mlabs/cellbound-3d:build-host"), role: builtin("build-host", ["cellbound-3d"]), hosts: { "JPSFF" => 1 },
      ),
    ]
    file.hosts == { "JPSFF" => Dev::Fleet::Host.new(name: "JPSFF", wsl_memory_gib: 48), "mac1" => Dev::Fleet::Host.new(name: "mac1") }
  end

  test "a file with no pools and no hosts is an empty fleet; a file with no hosts block declares no host" do
    Expect
    parse("{}") == Dev::Fleet::PoolsFile.new(pools: [], hosts: [])
    parse("hosts: { mac1: {} }") == Dev::Fleet::PoolsFile.new(pools: [], hosts: [Dev::Fleet::Host.new(name: "mac1")])
  end

  test "the parser keeps no state: two are one" do
    Expect
    Dev::Fleet::PoolsParser.new == Dev::Fleet::PoolsParser.new
  end

  test "a builtin may be spelled by name: `role: build-host` with `labels:` is the build host `labels:` alone is" do
    Expect
    parse("d3mlabs/dev: { build-host: { role: build-host, labels: [dev], hosts: { a: 1 } } }\nhosts: { a: {} }").pools ==
      parse("d3mlabs/dev: { build-host: { labels: [dev], hosts: { a: 1 } } }\nhosts: { a: {} }").pools
  end

  # dev#1207: a pools file places its owner's families alone.
  test "a scope of another owner is refused naming the key: #{which}" do
    When
    parse(text, owner: owner)

    Then
    e = raises(Dev::Fleet::PoolsParser::AnotherOwnersScopeError)
    e.message == said

    Where
    which                            | owner        | text                                                                                          | said
    "a lane at another owner's repo" | "d3mlabs"    | "JPDuchesne/snappy: { build-host: { labels: [snappy], hosts: { a: 1 } } }\nhosts: { a: {} }"  | "`JPDuchesne/snappy:` places families of JPDuchesne's scope, and this pools file is d3mlabs's — an owner places its own families; a lane at another owner's repo is that owner's to declare, in JPDuchesne's fleet"
    "another org's groups"           | "JPDuchesne" | "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: { a: 1 } } } }\nhosts: { a: {} }" | "`d3mlabs:` places families of d3mlabs's scope, and this pools file is JPDuchesne's — an owner places its own families; a lane at another owner's repo is that owner's to declare, in d3mlabs's fleet"
  end

  test "the owner is compared as GitHub reads it, case-blind: #{scope} is #{owner}'s" do
    Expect
    parse("#{scope}: { build-host: { labels: [dev], hosts: { a: 1 } } }\nhosts: { a: {} }", owner: owner).pools.map { |pool| pool.id.to_s } == ["#{scope}:build-host"]

    Where
    scope         | owner
    "d3mlabs/dev" | "D3MLabs"
    "D3mlabs/dev" | "d3mlabs"
  end

  test "#{said}" do
    When
    parse(text)

    Then
    e = raises(error)
    e.message.include?(said)

    Where
    text                                                                               | error | said
    "- a"                                                                              | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "the pools file is a mapping of scopes to pools (`<org>: <group>: <role>:`, `<owner/repo>: <role>:`) and a `hosts:` block, got [\"a\"]"
    "d3mlabs: [agent]"                                                                 | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "d3mlabs: is a mapping of its runner groups (`<group>: <role>: { … }`), got [\"agent\"]"
    "d3mlabs: { ai-flow: agent }"                                                      | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "d3mlabs:ai-flow: is a mapping of the group's roles (`<role>: { … }`) and its `workflows:`, got \"agent\""
    "d3mlabs: { ai-flow: { workflows: ai-flow, agent: { role: ai-flow:agent, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "group d3mlabs:ai-flow: `workflows:` is a list of `<project>: <path>` entries, the project a pin of the lock or dev (`workflows: [ai-flow: .github/workflows/ai-commands.yml]`), got \"ai-flow\""
    "d3mlabs: { ai-flow: { workflows: [.github/workflows/ai-commands.yml], agent: { role: ai-flow:agent, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "group d3mlabs:ai-flow: `workflows:` is a list of `<project>: <path>` entries, the project a pin of the lock or dev (`workflows: [ai-flow: .github/workflows/ai-commands.yml]`); \".github/workflows/ai-commands.yml\" is not one"
    "d3mlabs: { ai-flow: { workflows: [{ ai-flow: a.yml, dev: b.yml }], agent: { role: ai-flow:agent, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "group d3mlabs:ai-flow: `workflows:` is a list of `<project>: <path>` entries, the project a pin of the lock or dev (`workflows: [ai-flow: .github/workflows/ai-commands.yml]`); {\"ai-flow\" => \"a.yml\", \"dev\" => \"b.yml\"} is not one"
    "d3mlabs: { ai-flow: { workflows: [{ ai-flow: ai-commands.yml }], agent: { role: ai-flow:agent, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "group d3mlabs:ai-flow: `workflows:` `ai-flow: ai-commands.yml` names no reusable workflow — a workflow's path is under .github/workflows/ (`ai-flow: .github/workflows/<file>.yml`)"
    "d3mlabs: { ai-flow: { workflows: [{ ai-flow: .github/workflows/a.yml }, { ai-flow: .github/workflows/a.yml }], agent: { role: ai-flow:agent, hosts: { a: 1 } } } }\nhosts: { a: {} }" | Dev::Fleet::PoolsFile::DuplicateWorkflowError | "group d3mlabs:ai-flow: `workflows:` names `ai-flow: .github/workflows/a.yml` more than once"
    "d3mlabs: { ai-flow: { workflows: [{ ai-flow: .github/workflows/a.yml }] } }"      | Dev::Fleet::PoolsFile::WorkflowsWithoutPoolError | "group d3mlabs:ai-flow: `workflows:` admits callers to a group no pool is in — a runner group is its pools', so give it one (`d3mlabs:ai-flow: <role>: { … }`) or drop the key"
    "d3mlabs/dev: [build-host]"                                                        | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "d3mlabs/dev: is a mapping of its roles (`<role>: { … }`), got [\"build-host\"]"
    "d3mlabs: { ai-flow: { agent: 3 } }"                                               | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "d3mlabs:ai-flow:agent: is a mapping of the pool (`role:` or `labels:`, `repos:`, `visibility:`, `hosts:`), got 3"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, slots: 3, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError      | "pool d3mlabs:ai-flow:agent: takes role, labels, repos, visibility, hosts, not slots"
    "d3mlabs: { ai-flow: { agent: { hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "pool d3mlabs:ai-flow:agent: a pool's role is `role: <project>:<name>` (from a pinned roles archive), `labels: […]` (a build host, a human-made pool) or `role: agent` with `labels: […]` (dev's confined agent) — one is needed"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, labels: [a], hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError   | "pool d3mlabs:ai-flow:agent: a pool's role is `role: <project>:<name>` (from a pinned roles archive), `labels: […]` (a build host, a human-made pool) or `role: agent` with `labels: […]` (dev's confined agent) — a pinned role's labels are its own; drop `labels:`"
    "d3mlabs: { ai-flow: { agent: { role: 3, hosts: { a: 1 } } } }"                    | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "pool d3mlabs:ai-flow:agent: `role:` is a role in a pinned roles archive (`role: ai-flow:agent`), got 3"
    "d3mlabs: { ai-flow: { agent: { role: reviewer, hosts: { a: 1 } } } }"             | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "pool d3mlabs:ai-flow:agent: `role:` \"reviewer\" is not a role address"
    "d3mlabs: { agents: { agent: { role: agent, hosts: { a: 1 } } } }"                 | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "pool d3mlabs:agents:agent: `role: agent` is dev's builtin agent role, whose labels are the pool's to give — add `labels: […]` beside it"
    "d3mlabs: { agents: { agent: { role: agent, labels: ai, hosts: { a: 1 } } } }"     | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "pool d3mlabs:agents:agent: `labels:` is a list of labels (`labels: [ue-hosted]`), got \"ai\""
    "d3mlabs: { agents: { build-host: { role: agent, labels: [ai], hosts: { a: 1 } } } }" | Dev::Fleet::Pool::RoleNameError                       | "pool d3mlabs:agents:build-host: `role: agent, labels: [ai]` is dev's builtin 'agent'"
    "d3mlabs: { ai-flow: { agent: { role: d3mlabs/ai-flow:agent, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError        | "pool d3mlabs:ai-flow:agent: `role: d3mlabs/ai-flow:agent` addresses a repo — a pool's role is read from the roles archive the lock pins, named by the pin (`role: ai-flow:agent`), never from GitHub"
    "d3mlabs: { ue: { build-host: { labels: ue, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "pool d3mlabs:ue:build-host: `labels:` is a list of labels (`labels: [ue-hosted]`), got \"ue\""
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, repos: d3mlabs/dev, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "pool d3mlabs:ai-flow:agent: `repos:` is a list of owner/repo (`repos: [d3mlabs/dev]`), got \"d3mlabs/dev\""
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, visibility: true, hosts: { a: 1 } } } }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError   | "pool d3mlabs:ai-flow:agent: `visibility:` is one of selected | all, got true"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: [a] } } }"             | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "pool d3mlabs:ai-flow:agent: `hosts:` is a mapping of host to slots (`hosts: { JPSFF: 3 }`), got [\"a\"]"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: { a: many } } } }"     | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "pool d3mlabs:ai-flow:agent: `hosts: { a: \"many\" }` — slots are a whole number"
    "hosts: [JPSFF]"                                                                   | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "hosts: is a mapping of each host's facts (`<name>: { wsl_memory: 48GB }`, `<name>: {}` for none), got [\"JPSFF\"]"
    "hosts: { JPSFF: 48GB }"                                                           | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "hosts: JPSFF: is a mapping of the host's facts (`{ wsl_memory: 48GB }`, `{}` for none), got \"48GB\""
    "hosts: { JPSFF: { cores: 8 } }"                                                   | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "host JPSFF: takes wsl_memory, not cores"
    "hosts: { JPSFF: { wsl_memory: 48 } }"                                             | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "host JPSFF: `wsl_memory:` is a size as WSL spells it (`48GB`), got 48"
    "hosts: { JPSFF: { wsl_memory: lots } }"                                           | Dev::Fleet::PoolsParser::MalformedPoolsFileError         | "host JPSFF: `wsl_memory:` `lots` is not a memory size WSL accepts — a size like 8GB or 512MB"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: { a: 1 } } } }"        | Dev::Fleet::PoolsFile::UndeclaredHostError               | "pool d3mlabs:ai-flow:agent: `hosts:` names a, which has no line under the file's `hosts:`"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:reviewer, hosts: { a: 1 } } } }"     | Dev::Fleet::Pool::RoleNameError                          | "pool d3mlabs:ai-flow:agent: `role: ai-flow:reviewer` is the role 'reviewer', but the pool is keyed 'agent'"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: { a: 1 } }, reviewer: { role: ai-flow:reviewer, visibility: all, hosts: { a: 1 } } } }\nhosts: { a: {} }" | Dev::Fleet::PoolsFile::GroupVisibilityConflictError | "group d3mlabs:ai-flow: its pools disagree on `visibility:`"
    "d3mlabs: { ai flow: { agent: { role: ai-flow:agent, hosts: { a: 1 } } } }" | Dev::RunnerFamily::Id::MalformedIdError | "\"ai flow\" cannot be a family id's group"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: { a: 1 } } } }\nhosts: { 'a b': {} }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "hosts: a b: \"a b\" cannot be a host's name — a fleet's host name is a GitHub label"
    "d3mlabs: { ai-flow: { agent: { role: ai-flow:agent, hosts: { a: 1 } } } }\nhosts: { 'mac 1': {} }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "hosts: mac 1: \"mac 1\" cannot be a host's name"
    "d3mlabs/fleet: { fleet: { labels: [fleet], hosts: { a: 1 } } }\nhosts: { a: {} }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "pool d3mlabs/fleet:fleet: `fleet` is the fleet's management slot, which `dev runner join` enrolls on each host — not a pool"
    "d3mlabs: { ops: { fleet: { labels: [fleet], hosts: { a: 1 } } } }\nhosts: { a: {} }" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "pool d3mlabs:ops:fleet: `fleet` is the fleet's management slot"
    "d3mlabs: {{" | Dev::Fleet::PoolsParser::MalformedPoolsFileError | "the pools file is not YAML"
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host"
require "dev/fleet/plan"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PlanTest < Minitest::Test
  PLAN = Dev::Fleet::Plan
  AGENT_PIN = "d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1"

  # The plan as `plan.yml` spells it: schema first, the generation, hosts
  # by name with their kind, the fleet's management slot and their facts,
  # then families by id, groups by id.
  RENDERED = <<~YAML
    ---
    schema: 2
    generation:
      fleet: d3mlabs/fleet
      version: 2.4.0
      roles:
        ai-flow:
          repo: d3mlabs/ai-flow
          version: 1.3.0
    hosts:
      JPSFF:
        kind: bare-metal
        management: d3mlabs/fleet:fleet
        wsl_memory: 48GB
        families:
          d3mlabs/cellbound-3d:build-host:
            slots: 1
            role:
              labels:
              - cellbound-3d
              confined: false
          d3mlabs:ai-flow:agent:
            slots: 3
            role:
              address: ai-flow:agent@1.3.0
              labels:
              - ai-ask
              - ai-edit
              confined: true
      idle:
        kind: bare-metal
        management: d3mlabs/fleet:fleet
        families: {}
      mac1:
        kind: bare-metal
        management: d3mlabs/fleet:fleet
        families:
          d3mlabs:ai-flow:agent:
            slots: 1
            role:
              address: ai-flow:agent@1.3.0
              labels:
              - ai-ask
              - ai-edit
              confined: true
    groups:
      d3mlabs:ai-flow:
        visibility: selected
        repos:
        - d3mlabs/dev
        - d3mlabs/plans
        workflows:
        - #{AGENT_PIN}
      d3mlabs:ue-hosted:
        visibility: all
        repos: []
        workflows: []
  YAML
    .freeze

  class << self
    def id(text)
      Dev::RunnerFamily::Id.parse(text)
    end

    def agent_role
      PLAN::Role.new(labels: ["ai-ask", "ai-edit"], confined: true, address: Dev::RunnerRole::Address.parse("ai-flow:agent@1.3.0"))
    end

    def agent(slots)
      PLAN::Family.new(id: id("d3mlabs:ai-flow:agent"), slots: slots, role: agent_role)
    end

    def lane
      PLAN::Family.new(id: id("d3mlabs/cellbound-3d:build-host"), slots: 1, role: PLAN::Role.new(labels: ["cellbound-3d"], confined: false))
    end

    def plan(hosts_order: [0, 1, 2])
      hosts = [
        PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "mac1"), families: [agent(1)]),
        PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "JPSFF", wsl_memory_gib: 48), families: [lane, agent(3)]),
        PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "idle"), families: []),
      ]
      PLAN.new(
        generation: PLAN::Generation.new(fleet: "d3mlabs/fleet", version: "2.4.0", roles: { "ai-flow" => PLAN::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") }),
        hosts: hosts_order.map { |index| hosts[index] },
        groups: [
          PLAN::Group.new(
            id: id("d3mlabs:ue-hosted"), contract: Dev::RunnerGroupContract.new(name: "ue-hosted", visibility: "all"), repos: [],
          ),
          PLAN::Group.new(
            id: id("d3mlabs:ai-flow"), contract: Dev::RunnerGroupContract.new(name: "ai-flow", workflows: [AGENT_PIN]),
            repos: ["d3mlabs/plans", "d3mlabs/dev"],
          ),
        ],
      )
    end
  end

  def plan(...)
    self.class.plan(...)
  end

  test "render writes the plan sorted — hosts, families, groups, repos — so the same plan is the same bytes however it was built" do
    Expect
    plan.render == RENDERED
    plan(hosts_order: [2, 0, 1]).render == RENDERED
  end

  test "parse reads a rendered plan back as the same plan" do
    Expect
    PLAN.parse(RENDERED) == plan
    PLAN.parse(plan.render).render == RENDERED
  end

  test "two families of one role render its labels twice, never as an anchor: the document is data, not Ruby's object graph" do
    Given "one labels array shared by two hosts' families, as one resolved role is"
    labels = ["ai-ask"]
    role = PLAN::Role.new(labels: labels, confined: false)
    hosts = ["a", "b"].map do |name|
      PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: name), families: [PLAN::Family.new(id: self.class.id("d3mlabs:x:y"), slots: 1, role: role)])
    end

    When
    rendered = PLAN.new(generation: PLAN::Generation.new(fleet: "d3mlabs/fleet", version: "1.0.0", roles: {}), hosts: hosts, groups: []).render

    Then
    !rendered.include?("&1")
    rendered.scan("- ai-ask").size == 2
  end

  # dev#1217: a role with no address is one of dev's builtins, named by
  # the family's role segment — the build host, or the agent.
  test "a family's builtin is its id's role when the role has no address; a pinned role is no builtin — #{which}" do
    Expect
    PLAN::Family.new(id: self.class.id(family_id), slots: 1, role: role).builtin == builtin

    Where
    which            | family_id                         | role                                                        | builtin
    "a build host"   | "d3mlabs/cellbound-3d:build-host" | PLAN::Role.new(labels: ["cellbound-3d"], confined: false)   | "build-host"
    "dev's agent"    | "d3mlabs:agents:agent"            | PLAN::Role.new(labels: ["ai-build"], confined: true)        | "agent"
    "a pinned role"  | "d3mlabs:ai-flow:agent"           | agent_role                                                  | nil
  end

  test "dev's agent round-trips through the plan: a confined role with no address under a family keyed `agent`" do
    Given
    agents = PLAN::Family.new(id: self.class.id("d3mlabs:agents:agent"), slots: 2, role: PLAN::Role.new(labels: ["ai-build"], confined: true))
    built = PLAN.new(
      generation: PLAN::Generation.new(fleet: "d3mlabs/fleet", version: "1.0.0", roles: {}),
      hosts: [PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "mac1"), families: [agents])],
      groups: [PLAN::Group.new(id: self.class.id("d3mlabs:agents"), contract: Dev::RunnerGroupContract.new(name: "agents"), repos: ["d3mlabs/dev"])],
    )

    Expect
    PLAN.parse(built.render) == built
    PLAN.parse(built.render).hosts.first.families.first.builtin == "agent"
  end

  # dev#1207: a plan speaks for its fleet owner's families, and for those
  # the fleet's record holds, whatever their scope.
  test "a generation's owner is the fleet repo's, and it speaks for #{family_id} held by #{held_by.inspect}: #{speaks}" do
    Given
    generation = PLAN::Generation.new(fleet: "d3mlabs/fleet", version: "2.4.0", roles: {})

    Expect
    generation.owner == "d3mlabs"
    generation.speaks_for?(self.class.id(family_id), held_by: held_by) == speaks

    Where
    family_id                         | held_by            | speaks
    "d3mlabs:ai-flow:agent"           | nil                | true
    "d3mlabs/cellbound-3d:build-host" | nil                | true
    "D3MLabs/cellbound-3d:build-host" | nil                | true
    "JPDuchesne/snappy:agent"         | nil                | false
    "JPDuchesne/snappy:agent"         | "JPDuchesne/fleet" | false
    "JPDuchesne/snappy:agent"         | "d3mlabs/fleet"    | true
    "JPDuchesne:lane:agent"           | nil                | false
  end

  test "hosts and groups are held sorted, whatever order they were given" do
    Expect
    plan(hosts_order: [2, 0, 1]).hosts.map { |host| host.host.name } == ["JPSFF", "idle", "mac1"]
    plan.groups.map { |group| group.id.to_s } == ["d3mlabs:ai-flow", "d3mlabs:ue-hosted"]
  end

  test "a plan of a schema this dev does not know is refused naming `dev up` on the host" do
    When
    PLAN.parse("schema: 3\ngeneration: {}\n")

    Then
    e = raises(PLAN::UnknownSchemaError)
    e.message == "the plan is schema 3, and this dev reads schema 2 — a newer dev wrote it; run `dev up` on this host"
  end

  test "the plan's management slot is the fleet's: `<fleet>:fleet`, one slot, labels fleet and host-<name>" do
    Expect
    plan.management == Dev::Fleet::Management.new(fleet: "d3mlabs/fleet")
    plan.management.id.to_s == "d3mlabs/fleet:fleet"
    plan.management.slot_id.to_s == "d3mlabs/fleet:fleet:1"
    plan.management.labels(Dev::Fleet::HostName.new("JPSFF")) == ["fleet", "host-JPSFF"]
  end

  # The generation every malformed host line sits under, and a host
  # block's leading lines as schema 2 writes them.
  GENERATION = "schema: 2\ngeneration: { fleet: d3mlabs/fleet, version: 1.0.0, roles: {} }\n"
  HOST = "kind: bare-metal, management: d3mlabs/fleet:fleet"

  test "a document that is not a plan is refused: #{said}" do
    When
    PLAN.parse(text)

    Then
    e = raises(PLAN::MalformedPlanError)
    e.message.include?(said)

    Where
    text                                                                                        | said
    "- a"                                                                                       | "not a fleet plan: a mapping led by `schema:` is expected, got [\"a\"]"
    "generation: {}"                                                                            | "not a fleet plan: no `schema:` leads the document"
    "schema: 2\ngeneration: []\n"                                                               | "`generation:` is [], expected a mapping"
    "schema: 2\ngeneration: { version: 1.0.0, roles: {} }\nhosts: {}\ngroups: {}\n"             | "`fleet:` is nil, expected a string"
    "#{GENERATION}hosts: {}\n"                                                                  | "`groups:` is nil, expected a mapping"
    "schema: 2\ngeneration: { fleet: d3mlabs/fleet, version: 1.0.0, roles: { ai-flow: 3 } }\nhosts: {}\ngroups: {}\n" | "`roles: ai-flow:` is 3, expected a mapping"
    "#{GENERATION}hosts: { a: 1 }\ngroups: {}\n"                                                | "`hosts: a:` is 1, expected a mapping"
    "#{GENERATION}hosts: { a: { families: {} } }\ngroups: {}\n"                                 | "`kind:` is nil, expected a string"
    "#{GENERATION}hosts: { a: { kind: vm, management: d3mlabs/fleet:fleet, families: {} } }\ngroups: {}\n" | "host a: `kind: vm` — this dev reads bare-metal hosts"
    "#{GENERATION}hosts: { a: { kind: bare-metal, families: {} } }\ngroups: {}\n" | "`management:` is nil, expected a string"
    "#{GENERATION}hosts: { a: { kind: bare-metal, management: d3mlabs/other:fleet, families: {} } }\ngroups: {}\n" | "host a: `management: d3mlabs/other:fleet` is not the fleet's management slot (d3mlabs/fleet:fleet)"
    "#{GENERATION}hosts: { a: { #{HOST}, families: { d3mlabs:ai-flow: { slots: 1, role: { labels: [], confined: false } } } } }\ngroups: {}\n" | "`families: d3mlabs:ai-flow` is not a family's id"
    "#{GENERATION}hosts: { a: { #{HOST}, families: { d3mlabs:x:y: { slots: 1, role: { labels: [1], confined: false } } } } }\ngroups: {}\n" | "`labels:` holds [1], not labels"
    "#{GENERATION}hosts: { a: { #{HOST}, families: { d3mlabs:x:y: { slots: 1, role: { labels: [a], confined: 1 } } } } }\ngroups: {}\n" | "`confined:` is 1, not true or false"
    "#{GENERATION}hosts: { a: { #{HOST}, families: { d3mlabs:x:y: { slots: 1, role: { address: d3mlabs/x:y@1, labels: [a], confined: true } } } } }\ngroups: {}\n" | "`address: d3mlabs/x:y@1` is not a pinned role's address"
    "#{GENERATION}hosts: { a: { #{HOST}, families: { d3mlabs:x:y: { slots: 1, role: { labels: [a], confined: true } } } } }\ngroups: {}\n" | "not a fleet plan: `families: d3mlabs:x:y` has a role with no `address:`, and 'y' is no builtin role (build-host, agent)"
    "#{GENERATION}hosts: { a: { #{HOST}, wsl_memory: lots, families: {} } }\ngroups: {}\n" | "host a: `wsl_memory:` `lots` is not a memory size WSL accepts"
    "#{GENERATION}hosts: {}\ngroups: { d3mlabs: { visibility: all, repos: [], workflows: [] } }\n" | "`groups: d3mlabs` is not a group's id (`<org>:<group>`)"
    "#{GENERATION}hosts: {}\ngroups: { d3mlabs:x: { visibility: open, repos: [], workflows: [] } }\n" | "`groups: d3mlabs:x` has visibility \"open\""
    "#{GENERATION}hosts: {}\ngroups: { d3mlabs:x: { visibility: all, repos: [1], workflows: [] } }\n" | "`groups: d3mlabs:x` lists something other than repos and workflow pins"
    "#{GENERATION}hosts: { 'a b': { #{HOST}, families: {} } }\ngroups: {}\n" | "\"a b\" cannot be a host's name"
    "schema: {{" | "not a fleet plan: "
  end
end

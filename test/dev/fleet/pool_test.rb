# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/pool"
require "dev/runner_family/id"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PoolTest < Minitest::Test
  AGENT = Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow:agent")
  BUILTIN_AGENT = Dev::RunnerFamily::Id.parse("d3mlabs:agents:agent")
  BUILD_HOST = Dev::RunnerFamily::Id.parse("d3mlabs:ue-hosted:build-host")
  REPO_BUILD_HOST = Dev::RunnerFamily::Id.parse("d3mlabs/cellbound-3d:build-host")

  class << self
    def pinned(text)
      Dev::Fleet::Pool::Role::Pinned.new(address: Dev::RunnerRole::Address.parse(text))
    end

    # The build host: `labels:` alone.
    def inline(*labels)
      builtin(Dev::RunnerRole::BUILD_HOST_NAME, *labels)
    end

    def builtin(name, *labels)
      Dev::Fleet::Pool::Role::Builtin.new(name: name, labels: labels)
    end
  end

  def pinned(...)
    self.class.pinned(...)
  end

  def inline(...)
    self.class.inline(...)
  end

  def builtin(...)
    self.class.builtin(...)
  end

  test "an org pool with a pinned role: its group is the id's prefix, repos and slots as declared, visibility selected unless said" do
    When
    pool = Dev::Fleet::Pool.new(id: AGENT, role: pinned("ai-flow:agent"), hosts: { "JPSFF" => 3, "mac1" => 1 }, repos: ["d3mlabs/dev"])

    Then
    pool.org_scoped?
    pool.group == Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow")
    pool.visibility == "selected"
    !pool.open?
    pool.repos == ["d3mlabs/dev"]
    pool.hosts == { "JPSFF" => 3, "mac1" => 1 }
    pool.to_s == "d3mlabs:ai-flow:agent"
    pool.role.to_s == "role: ai-flow:agent"
  end

  test "a repo pool with a build host joins no group; its role is spelled by its labels alone" do
    When
    pool = Dev::Fleet::Pool.new(id: REPO_BUILD_HOST, role: inline("cellbound-3d"), hosts: { "JPSFF" => 1 })

    Then
    !pool.org_scoped?
    pool.group.nil?
    pool.repos == []
    pool.role.name == "build-host"
    pool.role.to_s == "labels: [cellbound-3d]"
  end

  test "an org pool of the builtin agent: keyed `agent`, its role spelled by name with the pool's labels" do
    When
    pool = Dev::Fleet::Pool.new(id: BUILTIN_AGENT, role: builtin("agent", "ai-build", "ai-ask"), hosts: { "JPSFF" => 2 }, repos: ["d3mlabs/dev"])

    Then
    pool.org_scoped?
    pool.group == Dev::RunnerFamily::Id.parse("d3mlabs:agents")
    pool.role == Dev::Fleet::Pool::Role::Builtin.new(name: "agent", labels: ["ai-build", "ai-ask"])
    pool.role.to_s == "role: agent, labels: [ai-build, ai-ask]"
  end

  test "an open group: visibility all, no selection" do
    When
    pool = Dev::Fleet::Pool.new(id: BUILD_HOST, role: inline("ue-hosted"), hosts: { "JPSFF" => 1 }, visibility: "all")

    Then
    pool.open?
  end

  test "two pools with the same id, role, repos, visibility and hosts are one" do
    Expect
    Dev::Fleet::Pool.new(id: AGENT, role: pinned("ai-flow:agent"), hosts: { "JPSFF" => 3 }) ==
      Dev::Fleet::Pool.new(id: AGENT, role: pinned("ai-flow:agent"), hosts: { "JPSFF" => 3 })
    Dev::Fleet::Pool.new(id: AGENT, role: pinned("ai-flow:agent"), hosts: { "JPSFF" => 3 }) !=
      Dev::Fleet::Pool.new(id: AGENT, role: pinned("ai-flow:agent"), hosts: { "JPSFF" => 2 })
  end

  test "#{id} is refused: #{error.name.split("::").last} — #{said}" do
    When
    Dev::Fleet::Pool.new(id: Dev::RunnerFamily::Id.parse(id), role: role, hosts: hosts, repos: repos, visibility: visibility)

    Then
    e = raises(error)
    e.message.include?(said)

    Where
    id                               | role                          | hosts            | repos                     | visibility | error                                 | said
    "d3mlabs:ai-flow"                | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::NotAFamilyError     | "pool d3mlabs:ai-flow: a pool is a family"
    "d3mlabs:ai-flow:agent:2"        | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::NotAFamilyError     | "a pool is a family"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent@1.3.0") | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::RoleVersionError    | "`role: ai-flow:agent@1.3.0` names a version — the version is the lock's (dependencies.rb pins ai-flow, `dev deps update` moves it); write `role: ai-flow:agent`"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:reviewer")    | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::RoleNameError       | "`role: ai-flow:reviewer` is the role 'reviewer', but the pool is keyed 'agent' — a pool's key is its role's name, the family's role segment on every host; key it `reviewer:`"
    "d3mlabs:ue-hosted:ue"           | inline("ue-hosted")           | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::RoleNameError       | "`labels: [ue-hosted]` is dev's builtin 'build-host' (`labels:` alone is a build-host's; the confined agent is `role: agent` with `labels:`), but the pool is keyed 'ue' — a pool's key is its role's name, the family's role segment on every host; key it `build-host:`, or a role of another name is a project's to declare and publish (`role: <project>:ue`)"
    "d3mlabs:ue-hosted:build-host"   | builtin("agent", "ai-build")  | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::RoleNameError       | "`role: agent, labels: [ai-build]` is dev's builtin 'agent' (`labels:` alone is a build-host's; the confined agent is `role: agent` with `labels:`), but the pool is keyed 'build-host' — a pool's key is its role's name, the family's role segment on every host; key it `agent:`"
    "d3mlabs:agents:reviewer"        | builtin("reviewer", "ai")     | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::RoleNameError       | "pool d3mlabs:agents:reviewer: `role: reviewer, labels: [ai]` names no builtin role — dev's are build-host and agent"
    "d3mlabs:ue-hosted:build-host"   | inline                        | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::LabelsError         | "`labels:` names no label — a runner advertises at least one"
    "d3mlabs:agents:agent"           | builtin("agent")              | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::LabelsError         | "pool d3mlabs:agents:agent: `labels:` names no label — a runner advertises at least one"
    "d3mlabs:ue-hosted:build-host"   | inline("ue", " ")             | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::LabelsError         | "`labels:` holds an empty label"
    "d3mlabs:ue-hosted:build-host"   | inline("ue", "ue")            | { "JPSFF" => 1 } | []                        | "selected" | Dev::Fleet::Pool::LabelsError         | "`labels:` names ue more than once"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | []                        | "public"   | Dev::Fleet::Pool::VisibilityError     | "`visibility: public` — one of selected | all"
    "d3mlabs/cellbound-3d:build-host" | inline("cellbound-3d")        | { "JPSFF" => 1 } | []                        | "all"      | Dev::Fleet::Pool::VisibilityError     | "`visibility: all` on a repo-scoped pool — a repo's runners join no group"
    "d3mlabs/cellbound-3d:build-host" | inline("cellbound-3d")        | { "JPSFF" => 1 } | ["d3mlabs/dev"]           | "selected" | Dev::Fleet::Pool::ReposError          | "`repos:` on a repo-scoped pool — a repo's runners reach that repo alone; a pool several repos use is an org's (`<org>: <group>: build-host:`)"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | ["d3mlabs/dev"]           | "all"      | Dev::Fleet::Pool::ReposError          | "`repos:` beside `visibility: all` — a group every repo at d3mlabs may use has no selection to write; drop one"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | ["dev"]                   | "selected" | Dev::Fleet::Pool::ReposError          | "`repos:` \"dev\" is not an owner/repo"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | ["acme/dev"]              | "selected" | Dev::Fleet::Pool::ReposError          | "`repos:` names acme/dev, which is not d3mlabs's — a runner group selects repos of its own org"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | { "JPSFF" => 1 } | ["d3mlabs/dev", "d3mlabs/dev"] | "selected" | Dev::Fleet::Pool::ReposError     | "`repos:` names d3mlabs/dev more than once"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | {}               | []                        | "selected" | Dev::Fleet::Pool::HostsError          | "`hosts:` names no host — a pool is slots on a host (`hosts: { JPSFF: 3 }`)"
    "d3mlabs:ai-flow:agent"          | pinned("ai-flow:agent")       | { "JPSFF" => 0 } | []                        | "selected" | Dev::Fleet::Pool::HostsError          | "`hosts: { JPSFF: 0 }` — a host carries one slot or more"
  end

  test "the org's spelling of a repo's owner is matched case-insensitively, as GitHub does" do
    When
    pool = Dev::Fleet::Pool.new(id: AGENT, role: pinned("ai-flow:agent"), hosts: { "JPSFF" => 1 }, repos: ["D3MLabs/dev"])

    Then
    pool.repos == ["D3MLabs/dev"]
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host"
require "dev/fleet/pool"
require "dev/fleet/pools_file"
require "dev/runner_family/id"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PoolsFileTest < Minitest::Test
  class << self
    def pool(id, role: "ai-flow:#{id.split(":").last}", hosts: { "JPSFF" => 1 }, repos: [], visibility: "selected")
      Dev::Fleet::Pool.new(
        id: Dev::RunnerFamily::Id.parse(id), role: Dev::Fleet::Pool::Role::Pinned.new(address: Dev::RunnerRole::Address.parse(role)),
        hosts: hosts, repos: repos, visibility: visibility,
      )
    end

    def build_host(id, labels: ["ue-hosted"], hosts: { "JPSFF" => 1 }, visibility: "selected")
      Dev::Fleet::Pool.new(
        id: Dev::RunnerFamily::Id.parse(id), role: Dev::Fleet::Pool::Role::Inline.new(labels: labels), hosts: hosts, visibility: visibility,
      )
    end

    def host(name, wsl_memory_gib: nil)
      Dev::Fleet::Host.new(name: name, wsl_memory_gib: wsl_memory_gib)
    end
  end

  def pool(...)
    self.class.pool(...)
  end

  def build_host(...)
    self.class.build_host(...)
  end

  def host(...)
    self.class.host(...)
  end

  test "the file groups its org pools by group prefix and answers which pools a host carries, both in declaration order" do
    Given
    agent = pool("d3mlabs:ai-flow:agent", hosts: { "JPSFF" => 3, "mac1" => 1 })
    reviewer = pool("d3mlabs:ai-flow:reviewer", hosts: { "mac1" => 1 })
    ue = build_host("d3mlabs:ue-hosted:build-host")
    lane = build_host("d3mlabs/cellbound-3d:build-host", labels: ["cellbound-3d"])

    When
    file = Dev::Fleet::PoolsFile.new(pools: [agent, reviewer, ue, lane], hosts: [host("JPSFF", wsl_memory_gib: 48), host("mac1"), host("idle")])

    Then
    file.groups == {
      Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow") => [agent, reviewer],
      Dev::RunnerFamily::Id.parse("d3mlabs:ue-hosted") => [ue],
    }
    file.pools_on(host("JPSFF", wsl_memory_gib: 48)) == [agent, ue, lane]
    file.pools_on(host("mac1")) == [agent, reviewer]
    file.pools_on(host("idle")) == []
    file.hosts.keys == ["JPSFF", "mac1", "idle"]
  end

  test "a pool on a host the hosts block has no line for is refused naming the pool, the host and the line to add" do
    When
    Dev::Fleet::PoolsFile.new(pools: [pool("d3mlabs:ai-flow:agent", hosts: { "JPSFF" => 1, "ghost" => 2 })], hosts: [host("JPSFF")])

    Then
    e = raises(Dev::Fleet::PoolsFile::UndeclaredHostError)
    e.message == "pool d3mlabs:ai-flow:agent: `hosts:` names ghost, which has no line under the file's `hosts:` — a host joins " \
      "the fleet there (`hosts: { ghost: {} }`), with its facts"
  end

  test "two pools with one id are refused" do
    When
    Dev::Fleet::PoolsFile.new(pools: [pool("d3mlabs:ai-flow:agent"), pool("d3mlabs:ai-flow:agent", hosts: { "JPSFF" => 2 })], hosts: [host("JPSFF")])

    Then
    e = raises(Dev::Fleet::PoolsFile::DuplicatePoolError)
    e.message == "pool d3mlabs:ai-flow:agent is declared more than once"
  end

  test "two pools in one group disagreeing on its visibility are refused: a runner group has one" do
    When
    Dev::Fleet::PoolsFile.new(
      pools: [pool("d3mlabs:ai-flow:agent"), pool("d3mlabs:ai-flow:reviewer", visibility: "all")], hosts: [host("JPSFF")],
    )

    Then
    e = raises(Dev::Fleet::PoolsFile::GroupVisibilityConflictError)
    e.message == "group d3mlabs:ai-flow: its pools disagree on `visibility:` (agent: selected, reviewer: all) — a runner group has one visibility"
  end

  test "a host declared but carrying no pool is a host of the fleet: a machine the plan leaves empty" do
    When
    file = Dev::Fleet::PoolsFile.new(pools: [], hosts: [host("idle")])

    Then
    file.pools == []
    file.groups == {}
    file.pools_on(host("idle")) == []
  end
end

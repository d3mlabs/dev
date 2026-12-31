# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "dev/fleet/enrolled"
require "dev/fleet/host"
require "dev/fleet/plan"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/slot_registration"
require "dev/version"

# The fleet the plan/apply tests speak in: d3mlabs/fleet at generation
# 2.4.0, pinning ai-flow 1.3.0; the `agent` family in the `ai-flow` group
# and a build-host lane of cellbound-3d on host `box`. Pure builders —
# every call returns fresh values, so tests share no state.
module FleetFixtures
  PLAN = Dev::Fleet::Plan
  FLEET = "d3mlabs/fleet"
  GENERATION = "2.4.0"
  AGENT_PIN = "d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1"
  AGENT_LABELS = ["ai-ask", "ai-edit"].freeze
  HOST = "box"
  # The diff's management line on a host that joined no fleet (dev#1208).
  MANAGEMENT_ABSENT = "{{x}} no management slot for #{FLEET} — `dev runner join #{FLEET}` on #{HOST}, then deploy".freeze
  # The management slot's dir and runner name on `box`, as `join` leaves them.
  MANAGEMENT_DIR = "actions-runner-fleet-d3mlabs-fleet"
  MANAGEMENT_NAME = "#{HOST}-fleet".freeze
  MANAGEMENT_LABELS = ["fleet", "host-#{HOST}"].freeze

  # @param text [String]
  # @return [Dev::RunnerFamily::Id]
  def id(text)
    Dev::RunnerFamily::Id.parse(text)
  end

  # @param labels [Array<String>]
  # @param confined [Boolean]
  # @param version [String] the pin the address carries
  # @return [Dev::Fleet::Plan::Role] the agent role as the plan reads it
  def agent_role(labels: AGENT_LABELS, confined: true, version: "1.3.0")
    PLAN::Role.new(labels: labels, confined: confined, address: Dev::RunnerRole::Address.parse("ai-flow:agent@#{version}"))
  end

  # @param slots [Integer]
  # @return [Dev::Fleet::Plan::Family] `d3mlabs:ai-flow:agent` with the slots
  def agent_family(slots, role: agent_role)
    PLAN::Family.new(id: id("d3mlabs:ai-flow:agent"), slots: slots, role: role)
  end

  # @return [Dev::Fleet::Plan::Family] `d3mlabs/cellbound-3d:build-host`, one slot, inline labels
  def lane_family(slots: 1)
    PLAN::Family.new(id: id("d3mlabs/cellbound-3d:build-host"), slots: slots, role: PLAN::Role.new(labels: ["cellbound-3d"], confined: false))
  end

  # @param repos [Array<String>] the group's selection
  # @return [Dev::Fleet::Plan::Group] `d3mlabs:ai-flow`, pinned to the agent workflow
  def agent_group(repos: ["d3mlabs/dev", "d3mlabs/plans"], workflows: [AGENT_PIN])
    PLAN::Group.new(id: id("d3mlabs:ai-flow"), contract: Dev::RunnerGroupContract.new(name: "ai-flow", workflows: workflows), repos: repos)
  end

  # @param families [Array<Dev::Fleet::Plan::Family>] what `box` holds
  # @param groups [Array<Dev::Fleet::Plan::Group>]
  # @param host [String] the one host's name
  # @param version [String] the generation
  # @return [Dev::Fleet::Plan]
  def fleet_plan(families: [agent_family(2)], groups: [agent_group], host: HOST, version: GENERATION)
    PLAN.new(
      generation: PLAN::Generation.new(fleet: FLEET, version: version, roles: { "ai-flow" => PLAN::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") }),
      hosts: [PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: host), families: families)],
      groups: groups,
    )
  end

  # The `pools` fact a deploy of a plan over the agent family alone writes
  # (Dev::Fleet::Inventory), as the publisher's receipt and an adopter's
  # lint read it.
  #
  # @param repos [Array<String>] the agent group's selection
  # @return [Hash{String => Hash}]
  def agent_pools_fact(repos: ["d3mlabs/dev", "d3mlabs/plans"])
    { "d3mlabs:ai-flow:agent" => { "labels" => AGENT_LABELS.dup, "visibility" => "selected", "repos" => repos } }
  end

  # The record `register --role ai-flow:agent` writes for a slot read from
  # the plan, stamped or not.
  #
  # @param fleet [String, nil]
  # @param generation [String, nil]
  # @param version [String] the declaring project's version the record names
  # @param confined_as [String, nil]
  # @return [Dev::SlotRegistration]
  def agent_registration(fleet: nil, generation: nil, version: "1.3.0", confined_as: "ai-agent")
    Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "ai-flow:agent", repo_given: false, confined_as: confined_as,
      dev_version: Dev::Version.current, role_address: Dev::RunnerRole::Address.parse("ai-flow:agent"), role_ref: version, role_version: version,
      fleet: fleet, generation: generation,
    )
  end

  # @return [Dev::SlotRegistration] a build host lane's record
  def lane_registration(fleet: nil, generation: nil)
    Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/cellbound-3d", org: false, role: nil, repo_given: true, confined_as: nil, dev_version: Dev::Version.current,
      fleet: fleet, generation: generation,
    )
  end

  # @return [Dev::SlotRegistration] the record of another owner's build host: JPDuchesne/snappy's
  def snappy_registration(fleet: nil, generation: nil)
    Dev::SlotRegistration.new(
      checkout: nil, repo: "JPDuchesne/snappy", org: false, role: nil, repo_given: true, confined_as: nil, dev_version: Dev::Version.current,
      fleet: fleet, generation: generation,
    )
  end

  # @param fleet [String]
  # @return [Dev::SlotRegistration] the record `dev runner join` writes for the fleet's management slot (dev#1208)
  def management_registration(fleet: FLEET)
    Dev::SlotRegistration.new(
      checkout: nil, repo: fleet, org: false, role: Dev::RunnerRole::MANAGEMENT_NAME, repo_given: false, confined_as: nil,
      dev_version: Dev::Version.current, fleet: fleet,
    )
  end

  # The management slot as `join` enrolls it on `box`: the dir, the runner
  # named after the host, the record naming the fleet.
  #
  # @param home [String]
  # @param agent_id [Integer] the registration id GitHub gave it
  # @return [String] the dir
  def write_management_enrollment(home, agent_id: 1)
    write_enrollment(home, MANAGEMENT_DIR, scope: FLEET, name: MANAGEMENT_NAME, registration: management_registration, agent_id: agent_id)
  end

  # @param number [Integer] the slot's ordinal
  # @param registration [Dev::SlotRegistration, nil]
  # @param labels [Array<String>, nil] GitHub's; nil when it lists no such runner
  # @param home [String] where the slot's dir is
  # @return [Dev::Fleet::Enrolled::Slot] agent slot `number` as enrolled
  def enrolled_agent_slot(number, registration: agent_registration, labels: AGENT_LABELS, home: "/home/runner")
    suffix = number == 1 ? "" : "-#{number}"
    Dev::Fleet::Enrolled::Slot.new(
      id: id("d3mlabs:ai-flow:agent:#{number}"), name: "#{HOST}-agent#{suffix}", dir: "#{home}/actions-runner-agent#{suffix}", scope: "d3mlabs",
      registration: registration, labels: labels,
    )
  end

  # @return [Dev::Fleet::Enrolled::Slot] the lane's one slot as enrolled
  def enrolled_lane_slot(registration: lane_registration, labels: ["cellbound-3d"], home: "/home/runner")
    Dev::Fleet::Enrolled::Slot.new(
      id: id("d3mlabs/cellbound-3d:build-host:1"), name: HOST, dir: "#{home}/actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d",
      registration: registration, labels: labels,
    )
  end

  # @return [Dev::Fleet::Enrolled::Slot] another owner's family on the same host: `JPDuchesne/snappy:build-host`, one slot
  def enrolled_snappy_slot(registration: snappy_registration, labels: ["snappy"], home: "/home/runner")
    Dev::Fleet::Enrolled::Slot.new(
      id: id("JPDuchesne/snappy:build-host:1"), name: HOST, dir: "#{home}/actions-runner-snappy", scope: "JPDuchesne/snappy",
      registration: registration, labels: labels,
    )
  end

  # @param labels [Array<String>, nil] GitHub's; nil when it lists no such runner
  # @param owner [String, nil] the dir's owner: who the slot's service runs as
  # @return [Dev::Fleet::Enrolled::Slot] the fleet's management slot on `box` as enrolled (dev#1208)
  def enrolled_management_slot(labels: MANAGEMENT_LABELS, owner: "jpd", home: "/home/jpd", agent_id: 41)
    Dev::Fleet::Enrolled::Slot.new(
      id: id("#{FLEET}:fleet:1"), name: MANAGEMENT_NAME, dir: "#{home}/#{MANAGEMENT_DIR}", scope: FLEET,
      registration: management_registration, labels: labels, owner: owner, agent_id: agent_id,
    )
  end

  # @return [Dev::Fleet::Enrolled::Group] `d3mlabs:ai-flow` as GitHub has it
  def github_agent_group(repos: ["d3mlabs/dev", "d3mlabs/plans"], workflows: [AGENT_PIN], visibility: "selected")
    Dev::Fleet::Enrolled::Group.new(id: id("d3mlabs:ai-flow"), visibility: visibility, workflows: workflows, repos: repos)
  end

  # An enrollment on disk the way config.sh leaves one, with its record.
  #
  # @param home [String]
  # @param dir_name [String]
  # @param scope [String] "owner" or "owner/repo"
  # @param name [String] the runner's name
  # @param pool [String, nil] the runner group, at an org
  # @param registration [Dev::SlotRegistration, nil] the record beside it
  # @param agent_id [Integer] the registration id GitHub gave the runner
  # @return [String] the dir
  def write_enrollment(home, dir_name, scope:, name:, pool: nil, registration: nil, agent_id: 1)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => agent_id, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json) if registration
    dir
  end
end

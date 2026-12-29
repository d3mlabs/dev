# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/slot_registration"
require "dev/version"
require "fileutils"
require "json"
require "tmpdir"

# The write boundary when the slot dir is another user's: records what
# `tee` and `chmod` were asked as whom, and lands the file so the
# round-trip can be read back.
class RecordingRegistrationExecutor
  attr_reader :captures, :systems

  def initialize
    @captures = []
    @systems = []
  end

  def capture(*argv, chdir: nil, stdin: nil, env: {})
    @captures << [argv, stdin]
    File.write(argv.last, stdin) if argv.include?("tee")
    ["", "", true]
  end

  def system(*argv, chdir: nil)
    @systems << argv
    true
  end
end

transform!(RSpock::AST::Transformation)
class Dev::SlotRegistrationTest < Minitest::Test
  # A role's remedy is spelled in the address form whatever `--role` typed
  # (plans#101): the address the record keeps, `--repo` when the family is
  # a lane at a repo other than the declaring one, and `from any directory`
  # for a pool — a lane or a build host registered from a checkout keeps
  # the checkout, whose engine and image are the slot's.
  test "the command and the remedy spell the register run that made the family — #{what}" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: checkout, repo: repo, org: org, role: role, repo_given: repo_given,
      confined_as: nil, dev_version: "0.9.35", role_address: address && Dev::RunnerRole::Address.parse(address),
    )

    Expect
    registration.command == command
    registration.remedy == remedy

    Where
    what | checkout | repo | org | role | repo_given | address | command | remedy
    "an org role from its declaring checkout: the address form, from any directory" | "/home/jp/src/ai-flow" | "d3mlabs/ai-flow" | true | "agent" | false | "d3mlabs/ai-flow:agent" | "dev runner register --role d3mlabs/ai-flow:agent" | "re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory"
    "an org role by address, no checkout"                                             | nil                         | "d3mlabs/ai-flow"       | true  | "d3mlabs/ai-flow:agent"      | false      | "d3mlabs/ai-flow:agent"         | "dev runner register --role d3mlabs/ai-flow:agent"                               | "re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory"
    "an org role by address at a ref: the ref typed is kept"                          | nil                         | "d3mlabs/ai-flow"       | true  | "d3mlabs/ai-flow:agent@main" | false      | "d3mlabs/ai-flow:agent"         | "dev runner register --role d3mlabs/ai-flow:agent@main"                          | "re-run `dev runner register --role d3mlabs/ai-flow:agent@main` from any directory"
    "an org role recorded with --repo (the access spelling before grant)"             | "/home/jp/src/ai-flow"      | "d3mlabs/ai-flow"       | true  | "agent"                      | true       | "d3mlabs/ai-flow:agent"         | "dev runner register --role d3mlabs/ai-flow:agent"                               | "re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory"
    "a lane from its referencing checkout: the address with --repo, from the checkout" | "/home/jp/src/cellbound-3d" | "d3mlabs/cellbound-3d" | false | "agent" | false | "d3mlabs/ai-flow:agent" | "dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/cellbound-3d" | "re-run `dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/cellbound-3d` from /home/jp/src/cellbound-3d"
    "a lane by address and --repo, no checkout" | nil | "d3mlabs/cellbound-3d" | false | "d3mlabs/ai-flow:agent" | true | "d3mlabs/ai-flow:agent" | "dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/cellbound-3d" | "re-run `dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/cellbound-3d` from any directory"
    "an ungrouped role from its own checkout: the address names the repo"            | "/home/jp/src/cellbound-3d" | "d3mlabs/cellbound-3d"  | false | "ue-farm"                    | false      | "d3mlabs/cellbound-3d:ue-farm"  | "dev runner register --role d3mlabs/cellbound-3d:ue-farm"                        | "re-run `dev runner register --role d3mlabs/cellbound-3d:ue-farm` from /home/jp/src/cellbound-3d"
    "a role's record without an address (before dev kept one): as typed"             | "/home/jp/src/plans"        | "d3mlabs/plans"         | true  | "reviewer"                   | false      | nil                             | "dev runner register --role reviewer"                                            | "re-run `dev runner register --role reviewer` from /home/jp/src/plans"
    "dev's agent in an org group: the labels are the pool's, not the record's"        | nil                         | "d3mlabs/dev"           | true  | "agent"                      | false      | nil                             | "dev runner register --org --role agent --labels <labels>"                       | "re-run `dev runner register --org --role agent --labels <labels>` from any directory"
    "dev's agent at a repo"                                                           | nil                         | "d3mlabs/dev"           | false | "agent"                      | true       | nil                             | "dev runner register --role agent --labels <labels> --repo d3mlabs/dev"          | "re-run `dev runner register --role agent --labels <labels> --repo d3mlabs/dev` from any directory"
    "a human's pool recorded with --repo (the same spelling)"                         | nil                         | "d3mlabs/ai-flow"       | true  | nil                          | true       | nil                             | "dev runner register --org"                                                      | "re-run `dev runner register --org` from any directory"
    "a human's pool (--org --labels)"                                                 | nil                         | "d3mlabs/ai-flow"       | true  | nil                          | false      | nil                             | "dev runner register --org"                                                      | "re-run `dev runner register --org` from any directory"
    "a build host from its repo"                                                      | "/home/jp/src/snappy"       | "d3mlabs/snappy"        | false | nil                          | false      | nil                             | "dev runner register"                                                            | "re-run `dev runner register` from /home/jp/src/snappy"
    "a build host for another repo"                                                   | "/home/jp"                  | "d3mlabs/ai-flow"       | false | nil                          | true       | nil                             | "dev runner register --repo d3mlabs/ai-flow"                                     | "re-run `dev runner register --repo d3mlabs/ai-flow` from /home/jp"
  end

  # dev#1208: the fleet's management slot is `join`'s record — role
  # `fleet` at the fleet repo, declared nowhere, held by the fleet at no
  # generation — and its command and remedy are join's, not register's.
  test "a management slot's record is join's: role fleet at the fleet, no address to miss, re-joined on this host — #{what}" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: repo, org: false, role: role, repo_given: false, confined_as: nil, dev_version: "0.9.50", fleet: fleet,
    )

    Expect
    registration.management? == management
    registration.role_without_address? == without_address
    registration.command == command
    registration.remedy == remedy
    registration.role_name == role_name

    Where
    what                                   | repo            | role        | fleet           | management | without_address | command                                       | remedy                                                                   | role_name
    "the management slot"                  | "d3mlabs/fleet" | "fleet"     | "d3mlabs/fleet" | true       | false           | "dev runner join d3mlabs/fleet --as <name>"   | "re-run `dev runner join d3mlabs/fleet --as <name>` on this host"        | "fleet"
    "a role named fleet no fleet holds"    | "d3mlabs/fleet" | "fleet"     | nil             | false      | true            | "dev runner register --role fleet"            | "re-run `dev runner register --role fleet` from any directory"           | "fleet"
    "a fleet's slot in another role"       | "d3mlabs/dev"   | "reviewer"  | "d3mlabs/fleet" | false      | true            | "dev runner apply"                            | "re-run `dev runner apply <archive>` with d3mlabs/fleet@an unrecorded generation's plan" | "reviewer"
  end

  test "a run that named no --role enrolled a build host — #{what} (dev#1061)" do
    Given
    registration = Dev::SlotRegistration.new(checkout: nil, repo: "d3mlabs/snappy", org: org, role: role, repo_given: false, confined_as: nil, dev_version: "0.9.45")

    Expect
    registration.build_host? == build_host

    Where
    what                              | org   | role                    | build_host
    "the repo's own runner"           | false | nil                     | true
    "a human's pool (--org --labels)" | true  | nil                     | true
    "a declared role at the org"      | true  | "d3mlabs/ai-flow:agent" | false
    "a lane at the repo"              | false | "agent"                 | false
  end

  test "the role's name is read offline from the record alone — #{what}" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: role, repo_given: false, confined_as: nil, dev_version: "0.9.45",
      role_address: address && Dev::RunnerRole::Address.parse(address),
    )

    Expect
    registration.role_name == name

    Where
    what                                                                                | role                         | address                 | name
    "the address kept names the role, whatever --role spelled"                          | "agent"                      | "d3mlabs/ai-flow:agent" | "agent"
    "a pinned address kept (a fleet deploy's record) names the role the same way"       | "ai-flow:agent@1.3.0"        | "ai-flow:agent"         | "agent"
    "no address kept: a bare --role is the name"                                        | "agent"                      | nil                     | "agent"
    "no address kept: a --role spelling an address (a record from before it was kept)"  | "d3mlabs/ai-flow:agent@main" | nil                     | "agent"
    "no address kept: a spelling that is not an address stands as typed"                | "d3mlabs/ai-flow"            | nil                     | "d3mlabs/ai-flow"
    "no --role: the build host"                                                         | nil                          | nil                     | Dev::RunnerRole::BUILD_HOST_NAME
  end

  test "the registration names the dev it was made under, and whether this dev is another" do
    Expect
    Dev::SlotRegistration.new(checkout: nil, repo: "o/r", org: false, role: nil, repo_given: false, confined_as: nil, dev_version: Dev::Version.current).registered_under.nil?
    Dev::SlotRegistration.new(checkout: nil, repo: "o/r", org: false, role: nil, repo_given: false, confined_as: nil, dev_version: "0.9.35").registered_under ==
      "registered under dev 0.9.35 (this is #{Dev::Version.current})"
  end

  test "written into the slot dir and read back whole; absent or unreadable, nothing" do
    Given "a slot dir the operator owns, and an empty one"
    dir = Dir.mktmpdir("slot-dir-")
    empty = Dir.mktmpdir("slot-dir-")
    registration = Dev::SlotRegistration.new(
      checkout: "/home/jp/src/ai-flow", repo: "d3mlabs/ai-flow", org: true, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: "0.9.36",
    )

    When
    Dev::SlotRegistration::Writer.new(executor: RecordingRegistrationExecutor.new, as_user: nil).write!(registration, runner_dir: dir)

    Then "the file is the record, world-readable (a job and the operator both read it); the read is the same value"
    File.file?(File.join(dir, Dev::SlotRegistration::FILE))
    format("%o", File.stat(File.join(dir, Dev::SlotRegistration::FILE)).mode & 0o777) == "644"
    Dev::SlotRegistration.read(dir) == registration
    Dev::SlotRegistration.read(empty).nil?

    Cleanup
    FileUtils.rm_rf([dir, empty])
  end

  test "the address, ref and version the role was read at round-trip; a record without them (dev#959's shape) reads with none; a malformed address reads as none" do
    Given
    dir = Dir.mktmpdir("slot-dir-")
    address = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
    addressed = Dev::SlotRegistration.new(
      checkout: "/home/jp/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: "0.9.40", role_address: address, role_ref: "v2", role_version: "2.4.1",
    )
    Dev::SlotRegistration::Writer.new(executor: RecordingRegistrationExecutor.new, as_user: nil).write!(addressed, runner_dir: dir)
    written = JSON.parse(File.read(File.join(dir, Dev::SlotRegistration::FILE)))

    older = Dir.mktmpdir("slot-dir-")
    File.write(File.join(older, Dev::SlotRegistration::FILE), JSON.generate(written.reject { |key, _| key.start_with?("role_") }))
    unversioned = Dir.mktmpdir("slot-dir-")
    File.write(File.join(unversioned, Dev::SlotRegistration::FILE), JSON.generate(written.reject { |key, _| key == "role_version" }))
    malformed = Dir.mktmpdir("slot-dir-")
    File.write(File.join(malformed, Dev::SlotRegistration::FILE), JSON.generate(written.merge("role_address" => "ai-flow agent")))

    Expect "the address is written as spelled, without a ref; the ref and the version beside it; the command spells the address, the lane's repo beside it"
    written["role_address"] == "d3mlabs/ai-flow:agent"
    written["role_ref"] == "v2"
    written["role_version"] == "2.4.1"
    Dev::SlotRegistration.read(dir) == addressed
    addressed.command == "dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/cellbound-3d"
    Dev::SlotRegistration.read(older) == Dev::SlotRegistration.new(
      checkout: "/home/jp/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: "0.9.40",
    )
    Dev::SlotRegistration.read(older).role_address.nil?
    Dev::SlotRegistration.read(older).role_version.nil?
    Dev::SlotRegistration.read(unversioned) == Dev::SlotRegistration.new(
      checkout: "/home/jp/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: "0.9.40", role_address: address, role_ref: "v2",
    )
    Dev::SlotRegistration.read(malformed).nil?

    Cleanup
    FileUtils.rm_rf([dir, older, unversioned, malformed])
  end

  # plans#105: a slot a fleet deploy enrolls is read at a pinned address,
  # `<project>:<name>@<version>`; the record keeps that spelling.
  test "a pinned role address round-trips through the record as spelled" do
    Given
    dir = Dir.mktmpdir("slot-dir-")
    pinned = Dev::RunnerRole::Address.parse("ai-flow:agent@1.3.0")
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: false, role: "ai-flow:agent@1.3.0", repo_given: false,
      confined_as: "ai-agent", dev_version: "1.5.0", role_address: pinned, role_ref: "1.3.0", role_version: "1.3.0",
    )

    When
    Dev::SlotRegistration::Writer.new(executor: RecordingRegistrationExecutor.new, as_user: nil).write!(registration, runner_dir: dir)

    Then
    JSON.parse(File.read(File.join(dir, Dev::SlotRegistration::FILE)))["role_address"] == "ai-flow:agent@1.3.0"
    Dev::SlotRegistration.read(dir) == registration
    Dev::SlotRegistration.read(dir).role_address.is_a?(Dev::RunnerRole::Address::Pinned)
    # a pin names a project, not a repo: nothing for `--repo` to restate
    registration.command == "dev runner register --role ai-flow:agent@1.3.0"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#105 phase 2 (dev#1083): `dev runner apply` holds a slot under
  # the fleet and generation that placed it; the record keeps both.
  test "the fleet and generation round-trip; a record from before them reads with none" do
    Given
    dir = Dir.mktmpdir("slot-dir-")
    bare = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "ai-flow:agent@1.3.0", repo_given: false,
      confined_as: "ai-agent", dev_version: "1.5.0", role_address: Dev::RunnerRole::Address.parse("ai-flow:agent"), role_ref: "1.3.0", role_version: "1.3.0",
    )
    held = bare.held_by(fleet: "d3mlabs/fleet", generation: "2.4.0")

    When
    Dev::SlotRegistration::Writer.new(executor: RecordingRegistrationExecutor.new, as_user: nil).write!(held, runner_dir: dir)

    Then
    record = JSON.parse(File.read(File.join(dir, Dev::SlotRegistration::FILE)))
    record.slice("fleet", "generation") == { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0" }
    Dev::SlotRegistration.read(dir) == held
    held != bare
    held.fleet_generation == "d3mlabs/fleet@2.4.0"
    bare.fleet_generation.nil?
    Dev::SlotRegistration.read(dir).with(generation: nil).fleet_generation == "d3mlabs/fleet@an unrecorded generation"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a fleet's slot is remade by `dev runner apply` with the fleet's plan, never by a register run" do
    Given
    held = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "ai-flow:agent@1.3.0", repo_given: false,
      confined_as: nil, dev_version: "1.5.0", fleet: "d3mlabs/fleet", generation: "2.4.0",
    )

    Expect
    held.command == "dev runner apply"
    held.remedy == "re-run `dev runner apply <archive>` with d3mlabs/fleet@2.4.0's plan"
  end

  # plans#95: the record's `job_identity` key became `confined_as`, read
  # under the old key for one release; dev#1042 dropped that read. A record
  # still spelling it names no identity — and, written before the address
  # was kept, is the drift status reports (#role_without_address?).
  test "the confined identity is written as `confined_as`; a record still spelling `job_identity` reads with none" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: "/home/jp/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "ue-farm", repo_given: false,
      confined_as: "ai-agent", dev_version: "1.2.0",
    )
    dir = Dir.mktmpdir("slot-dir-")
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
    written = JSON.parse(File.read(File.join(dir, Dev::SlotRegistration::FILE)))
    older = Dir.mktmpdir("slot-dir-")
    File.write(File.join(older, Dev::SlotRegistration::FILE), JSON.generate(written.reject { |key, _| key == "confined_as" }.merge("job_identity" => "ai-agent")))

    Expect
    written.key?("confined_as")
    !written.key?("job_identity")
    Dev::SlotRegistration.read(dir) == registration
    Dev::SlotRegistration.read(older).confined_as.nil?
    Dev::SlotRegistration.read(older).role_without_address?

    Cleanup
    FileUtils.rm_rf([dir, older])
  end

  # dev#1042: a role is known by its address; a record naming a role and no
  # address is the shape before it, and nothing lends a role to it. A
  # builtin is declared nowhere, so its record has no address to lack.
  test "a record names a role without an address only when it names a role and no address — #{what}" do
    Expect
    Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: org, role: role, repo_given: false, confined_as: nil, dev_version: "1.0.0",
      role_address: address && Dev::RunnerRole::Address.parse(address), role_ref: ref,
    ).role_without_address? == drift

    Where
    what                                              | org   | role                       | address                    | ref  | drift
    "a role by address, the ref read"                 | true  | "d3mlabs/ai-flow:reviewer" | "d3mlabs/ai-flow:reviewer" | "v2" | false
    "a role from its checkout (the tree is the ref)"  | true  | "reviewer"                 | "d3mlabs/ai-flow:reviewer" | nil  | false
    "a role recorded before the address was kept"     | true  | "reviewer"                 | nil                        | nil  | true
    "a lane recorded before the address was kept"     | false | "reviewer"                 | nil                        | nil  | true
    "dev's agent: the builtin, no address to keep"    | true  | "agent"                    | nil                        | nil  | false
    "a build host: no role, no address"               | false | nil                        | nil                        | nil  | false
    "a human's pool: no role, no address"             | true  | nil                        | nil                        | nil  | false
  end

  # dev#1217: the record `--role agent --labels …` writes names the builtin
  # and no address; one naming `agent` at an address is a project's role of
  # that name (ai-flow's, before it dropped it), not dev's.
  test "a record is dev's agent only when it names the builtin and no address — #{what}" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/dev", org: org, role: role, repo_given: false, confined_as: confined_as, dev_version: "1.0.0",
      role_address: address && Dev::RunnerRole::Address.parse(address),
    )

    Expect
    registration.agent? == agent
    registration.builtin? == builtin
    registration.build_host? == build_host

    Where
    what                                    | org   | role                    | address                 | confined_as | agent | builtin | build_host
    "the agent in an org group"             | true  | "agent"                 | nil                     | "ai-agent"  | true  | true    | false
    "the agent at a repo"                   | false | "agent"                 | nil                     | "ai-agent"  | true  | true    | false
    "a project's role named agent"          | true  | "agent"                 | "d3mlabs/ai-flow:agent" | "ai-agent"  | false | false   | false
    "a pinned role named agent"             | true  | "ai-flow:agent@1.3.0"   | "ai-flow:agent"         | "ai-agent"  | false | false   | false
    "a build host"                          | false | nil                     | nil                     | nil         | false | true    | true
    "a human's pool"                        | true  | nil                     | nil                     | nil         | false | true    | true
  end

  test "a record that is not one — malformed, or another shape's JSON — reads as none" do
    Given
    dir = Dir.mktmpdir("slot-dir-")
    File.write(File.join(dir, Dev::SlotRegistration::FILE), content)

    Expect
    Dev::SlotRegistration.read(dir).nil?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    content                     | _
    "not json"                  | nil
    JSON.generate("repo" => 1)  | nil
    JSON.generate([])           | nil
  end

  test "in another user's slot dir the record is written as that user: tee from stdin, then chmod" do
    Given "a slot dir the runner user owns"
    dir = Dir.mktmpdir("slot-dir-")
    executor = RecordingRegistrationExecutor.new
    registration = Dev::SlotRegistration.new(
      checkout: "/home/jp/src/ai-flow", repo: "d3mlabs/ai-flow", org: true, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: "0.9.36",
    )

    When
    Dev::SlotRegistration::Writer.new(executor: executor, as_user: "runner").write!(registration, runner_dir: dir)

    Then
    path = File.join(dir, Dev::SlotRegistration::FILE)
    executor.captures.length == 1
    executor.captures.fetch(0).fetch(0).first(3) == ["sudo", "-u", "runner"]
    executor.captures.fetch(0).fetch(0).last(2) == ["tee", path]
    JSON.parse(executor.captures.fetch(0).fetch(1)) == JSON.parse(registration.to_json)
    executor.systems.fetch(0).last(3) == ["chmod", "0644", path]
    Dev::SlotRegistration.read(dir) == registration

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

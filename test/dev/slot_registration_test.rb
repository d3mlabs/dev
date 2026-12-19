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
  test "the command and the remedy spell the register run that made the family — #{what}" do
    Given
    registration = Dev::SlotRegistration.new(
      checkout: checkout, repo: "d3mlabs/ai-flow", org: org, role: role, repo_given: repo_given,
      confined_as: nil, dev_version: "0.9.35",
    )

    Expect
    registration.command == command
    registration.remedy == remedy

    Where
    what                                                                          | checkout               | org   | role                    | repo_given | command                                                         | remedy
    "an org role from its checkout (no --org: the group is the scope)"            | "/home/jp/src/ai-flow" | true  | "agent"                 | false      | "dev runner register --role agent"                              | "re-run `dev runner register --role agent` from /home/jp/src/ai-flow"
    "an org role by address, no checkout"                                         | nil                    | true  | "d3mlabs/ai-flow:agent" | false      | "dev runner register --role d3mlabs/ai-flow:agent"              | "re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory"
    "an org role recorded with --repo (the access spelling before grant)"         | "/home/jp/src/ai-flow" | true  | "agent"                 | true       | "dev runner register --role agent"                              | "re-run `dev runner register --role agent` from /home/jp/src/ai-flow"
    "a human's pool recorded with --repo (the same spelling)"                     | nil                    | true  | nil                     | true       | "dev runner register --org"                                     | "re-run `dev runner register --org` from any directory"
    "a human's pool (--org --labels)"                                             | nil                    | true  | nil                     | false      | "dev runner register --org"                                     | "re-run `dev runner register --org` from any directory"
    "a build host from its repo"                                                  | "/home/jp/src/snappy"  | false | nil                     | false      | "dev runner register"                                           | "re-run `dev runner register` from /home/jp/src/snappy"
    "a build host for another repo"                                               | "/home/jp"             | false | nil                     | true       | "dev runner register --repo d3mlabs/ai-flow"                    | "re-run `dev runner register --repo d3mlabs/ai-flow` from /home/jp"
    "a repo-scoped role, no checkout"                                             | nil                    | false | "ue-farm"               | true       | "dev runner register --role ue-farm --repo d3mlabs/ai-flow"     | "re-run `dev runner register --role ue-farm --repo d3mlabs/ai-flow` from any directory"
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
    Given "a slot dir the operator owns"
    dir = Dir.mktmpdir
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
    Dev::SlotRegistration.read(Dir.mktmpdir).nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the address, ref and version the role was read at round-trip; a record without them (dev#959's shape) reads with none; a malformed address reads as none" do
    Given
    dir = Dir.mktmpdir
    address = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
    addressed = Dev::SlotRegistration.new(
      checkout: "/home/jp/src/cellbound-3d", repo: "d3mlabs/cellbound-3d", org: false, role: "agent", repo_given: false,
      confined_as: "ai-agent", dev_version: "0.9.40", role_address: address, role_ref: "v2", role_version: "2.4.1",
    )
    Dev::SlotRegistration::Writer.new(executor: RecordingRegistrationExecutor.new, as_user: nil).write!(addressed, runner_dir: dir)
    written = JSON.parse(File.read(File.join(dir, Dev::SlotRegistration::FILE)))

    older = Dir.mktmpdir
    File.write(File.join(older, Dev::SlotRegistration::FILE), JSON.generate(written.reject { |key, _| key.start_with?("role_") }))
    unversioned = Dir.mktmpdir
    File.write(File.join(unversioned, Dev::SlotRegistration::FILE), JSON.generate(written.reject { |key, _| key == "role_version" }))
    malformed = Dir.mktmpdir
    File.write(File.join(malformed, Dev::SlotRegistration::FILE), JSON.generate(written.merge("role_address" => "ai-flow agent")))

    Expect "the address is written as spelled, without a ref; the ref and the version beside it; the command stays `--role` as typed"
    written["role_address"] == "d3mlabs/ai-flow:agent"
    written["role_ref"] == "v2"
    written["role_version"] == "2.4.1"
    Dev::SlotRegistration.read(dir) == addressed
    addressed.command == "dev runner register --role agent"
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
    dir = Dir.mktmpdir
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
    written = JSON.parse(File.read(File.join(dir, Dev::SlotRegistration::FILE)))
    older = Dir.mktmpdir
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
  # address is the shape before it, and nothing lends a role to it.
  test "a record names a role without an address only when it names a role and no address — #{what}" do
    Expect
    Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: org, role: role, repo_given: false, confined_as: nil, dev_version: "1.0.0",
      role_address: address && Dev::RunnerRole::Address.parse(address), role_ref: ref,
    ).role_without_address? == drift

    Where
    what                                              | org   | role                    | address                 | ref  | drift
    "a role by address, the ref read"                 | true  | "d3mlabs/ai-flow:agent" | "d3mlabs/ai-flow:agent" | "v2" | false
    "a role from its checkout (the tree is the ref)"  | true  | "agent"                 | "d3mlabs/ai-flow:agent" | nil  | false
    "a role recorded before the address was kept"     | true  | "agent"                 | nil                     | nil  | true
    "a lane recorded before the address was kept"     | false | "agent"                 | nil                     | nil  | true
    "a build host: no role, no address"               | false | nil                     | nil                     | nil  | false
    "a human's pool: no role, no address"             | true  | nil                     | nil                     | nil  | false
  end

  test "a record that is not one — malformed, or another shape's JSON — reads as none" do
    Given
    dir = Dir.mktmpdir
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
    dir = Dir.mktmpdir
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

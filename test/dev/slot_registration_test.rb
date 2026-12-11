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
      job_identity: nil, dev_version: "0.9.35",
    )

    Expect
    registration.command == command
    registration.remedy == remedy

    Where
    what                                | checkout                 | org   | role      | repo_given | command                                                        | remedy
    "an org role from its checkout"     | "/home/jp/src/ai-flow"   | true  | "agent"   | false      | "dev runner register --org --role agent"                       | "re-run `dev runner register --org --role agent` from /home/jp/src/ai-flow"
    "a build host from its repo"        | "/home/jp/src/snappy"    | false | nil       | false      | "dev runner register"                                          | "re-run `dev runner register` from /home/jp/src/snappy"
    "a build host for another repo"     | "/home/jp"               | false | nil       | true       | "dev runner register --repo d3mlabs/ai-flow"                   | "re-run `dev runner register --repo d3mlabs/ai-flow` from /home/jp"
    "a repo-scoped role, no checkout"   | nil                      | false | "ue-farm" | true       | "dev runner register --role ue-farm --repo d3mlabs/ai-flow"    | "re-run `dev runner register --role ue-farm --repo d3mlabs/ai-flow` from any directory"
  end

  test "the registration names the dev it was made under, and whether this dev is another" do
    Expect
    Dev::SlotRegistration.new(checkout: nil, repo: "o/r", org: false, role: nil, repo_given: false, job_identity: nil, dev_version: Dev::Version.current).registered_under.nil?
    Dev::SlotRegistration.new(checkout: nil, repo: "o/r", org: false, role: nil, repo_given: false, job_identity: nil, dev_version: "0.9.35").registered_under ==
      "registered under dev 0.9.35 (this is #{Dev::Version.current})"
  end

  test "written into the slot dir and read back whole; absent or unreadable, nothing" do
    Given "a slot dir the operator owns"
    dir = Dir.mktmpdir
    registration = Dev::SlotRegistration.new(
      checkout: "/home/jp/src/ai-flow", repo: "d3mlabs/ai-flow", org: true, role: "agent", repo_given: false,
      job_identity: "ai-agent", dev_version: "0.9.36",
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
      job_identity: "ai-agent", dev_version: "0.9.36",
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

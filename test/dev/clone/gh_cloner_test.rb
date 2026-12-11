# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/clone"
require "fileutils"
require "pathname"
require "tmpdir"

# An executor stand-in over the gh CLI boundary, recording argv and answering
# a scripted exit status (and, for captures, a scripted stdout) — the one
# true boundary this module has. Subclasses the real executor so the
# cloner's typed constructor accepts it.
class RecordingCloneExecutor < Dev::Clone::GhCloner::Executor
  attr_reader :argvs

  def initialize(success: true, stdout: "")
    @success = success
    @stdout = stdout
    @argvs = []
  end

  def system(*argv)
    @argvs << argv
    @success
  end

  def capture(*argv)
    @argvs << argv
    [@stdout, @success]
  end
end unless defined?(RecordingCloneExecutor)

transform!(RSpock::AST::Transformation)
class Dev::Clone::GhClonerTest < Minitest::Test
  test "clones through gh into the destination, creating parent directories" do
    Given "a destination whose host/org levels don't exist yet"
    root = Dir.mktmpdir("gh-cloner-")
    destination = Pathname(root) / "github.com" / "acme" / "widget"
    executor = RecordingCloneExecutor.new
    cloner = Dev::Clone::GhCloner.new(executor: executor)

    When "we clone"
    cloner.clone("acme/widget", destination)

    Then "gh repo clone ran with the full name and path, and the parents exist"
    executor.argvs == [["gh", "repo", "clone", "acme/widget", destination.to_s]]
    File.directory?(destination.dirname)

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the real executor runs argv with the child's stdout redirected to stderr" do
    Given "a real file standing in for stderr"
    root = Dir.mktmpdir("gh-cloner-")
    stderr_path = File.join(root, "stderr.txt")
    original_stderr = $stderr

    When "we run a command that writes to stdout"
    succeeded = File.open(stderr_path, "w") do |stand_in|
      $stderr = stand_in
      Dev::Clone::GhCloner::Executor.new.system("echo", "cloned")
    end

    Then "it reports success and the child's stdout landed on stderr"
    succeeded == true
    File.read(stderr_path) == "cloned\n"

    Cleanup
    $stderr = original_stderr
    FileUtils.rm_rf(root)
  end

  test "the real executor reports a failing command as false" do
    Expect "a non-zero exit maps to false"
    Dev::Clone::GhCloner::Executor.new.system("false") == false
  end

  test "a failing gh clone raises CloneFailedError" do
    Given "an executor whose gh invocation fails"
    root = Dir.mktmpdir("gh-cloner-")
    destination = Pathname(root) / "github.com" / "acme" / "widget"
    cloner = Dev::Clone::GhCloner.new(executor: RecordingCloneExecutor.new(success: false))

    When "we clone"
    cloner.clone("acme/widget", destination)

    Then
    raises Dev::Clone::GhCloner::CloneFailedError

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "canonical_full_name asks gh for nameWithOwner and returns it trimmed" do
    Given "an executor answering GitHub's spelling of the owner"
    executor = RecordingCloneExecutor.new(stdout: "JPDuchesne/unreal-engine-css\n")
    cloner = Dev::Clone::GhCloner.new(executor: executor)

    When "we look up the typed name"
    canonical = cloner.canonical_full_name("jpduchesne/unreal-engine-css")

    Then "the lookup went through gh repo view, and the answer is the bare owner/repo"
    canonical == "JPDuchesne/unreal-engine-css"
    executor.argvs == [
      ["gh", "repo", "view", "jpduchesne/unreal-engine-css", "--json", "nameWithOwner", "--jq", ".nameWithOwner"],
    ]
  end

  test "a lookup that #{reason} raises LookupFailedError naming the remedy" do
    Given "an executor whose gh repo view #{reason}"
    cloner = Dev::Clone::GhCloner.new(executor: RecordingCloneExecutor.new(success: success, stdout: stdout))

    When "we look up a name"
    error = assert_raises(Dev::Clone::GhCloner::LookupFailedError) { cloner.canonical_full_name("acme/widget") }

    Then "the error names the lookup and gh auth"
    assert_includes error.message, "gh repo view acme/widget"
    assert_includes error.message, "gh auth login"

    Where
    reason                 | success | stdout
    "exits non-zero"       | false   | ""
    "prints nothing"       | true    | "\n"
  end

  test "the real executor captures a command's stdout with its success" do
    Expect "stdout comes back with true on exit 0, and a non-zero exit comes back false"
    Dev::Clone::GhCloner::Executor.new.capture("echo", "acme/widget") == ["acme/widget\n", true]
    Dev::Clone::GhCloner::Executor.new.capture("false") == ["", false]
  end

  test "the real executor reports a missing command as a failed capture" do
    Expect "no raise: the remedy belongs to the caller's error"
    Dev::Clone::GhCloner::Executor.new.capture("dev-no-such-command-#{$PID}") == ["", false]
  end
end

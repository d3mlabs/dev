# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "tmpdir"
require "dev/fleet/service_context"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::ServiceContextTest < Minitest::Test
  # The service session's boundary: answers each command by its last
  # tokens, recording the whole argv `env -i` was given.
  class SessionExecutor
    attr_reader :calls

    # @param failing [Hash{Array<String> => String}] a command's tail and what it printed on stderr
    def initialize(failing: {})
      @failing = failing
      @calls = []
    end

    def capture(*argv, chdir: nil)
      @calls << argv
      tail, err = @failing.find { |command, _err| argv.last(command.length) == command }
      tail ? ["", err, false] : ["ok\n", "", true]
    end
  end

  def setup
    @dir = Dir.mktmpdir
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def context(executor: SessionExecutor.new, host_os: "darwin")
    Dev::Fleet::ServiceContext.new(runner_dir: @dir, operator: "jpd", home: "/Users/jpd", host_os: host_os, executor: executor, dev_bin: "/opt/dev/bin/dev")
  end

  test "the job's environment is the dir's `.path` and `.env` under the operator's HOME, USER and LOGNAME — nothing of this shell" do
    Given
    File.write(File.join(@dir, ".path"), "/opt/brew/bin:/usr/bin\n")
    File.write(File.join(@dir, ".env"), "LANG=C\n\nGH_TOKEN=ghp_x\n")

    Expect
    context.environment == ["HOME=/Users/jpd", "USER=jpd", "LOGNAME=jpd", "PATH=/opt/brew/bin:/usr/bin", "LANG=C", "GH_TOKEN=ghp_x"]
    context.argv(["gh", "auth", "status"]) == ["env", "-i", "HOME=/Users/jpd", "USER=jpd", "LOGNAME=jpd", "PATH=/opt/brew/bin:/usr/bin", "LANG=C", "GH_TOKEN=ghp_x", "gh", "auth", "status"]
  end

  test "a dir config.sh left no `.path` in gives the job this process's PATH; no `.env` exports nothing" do
    Expect
    context.environment == ["HOME=/Users/jpd", "USER=jpd", "LOGNAME=jpd", "PATH=#{ENV.fetch("PATH")}"]
  end

  test "check! runs this dev's own `bin/dev --version`, then `gh auth status`, each as the job would; both passing, nothing is said" do
    Given
    File.write(File.join(@dir, ".path"), "/usr/bin\n")
    executor = SessionExecutor.new

    When
    context(executor: executor).check!

    Then
    executor.calls == [
      ["env", "-i", "HOME=/Users/jpd", "USER=jpd", "LOGNAME=jpd", "PATH=/usr/bin", "/opt/dev/bin/dev", "--version"],
      ["env", "-i", "HOME=/Users/jpd", "USER=jpd", "LOGNAME=jpd", "PATH=/usr/bin", "gh", "auth", "status"],
    ]
  end

  test "dev failing in the session refuses naming the command, the session and the PATH captured at registration — before gh is tried" do
    Given
    executor = SessionExecutor.new(failing: { ["/opt/dev/bin/dev", "--version"] => "env: ruby: No such file or directory" })

    When
    context(executor: executor, host_os: "linux").check!

    Then
    e = raises(Dev::Fleet::ServiceContext::ServiceContextError)
    e.message == "`dev --version` fails in the management slot's service session (as jpd, the systemd unit's): env: ruby: No such file or directory\n  " \
      "the job's PATH is #{@dir}/.path, captured at registration: put dev's prefix on jpd's PATH and re-run `dev runner join`"
    executor.calls.length == 1
  end

  test "gh failing in the session refuses with the OS's remedy — #{os}" do
    Given
    executor = SessionExecutor.new(failing: { ["gh", "auth", "status"] => "You are not logged into any GitHub hosts." })

    When
    context(executor: executor, host_os: os).check!

    Then
    e = raises(Dev::Fleet::ServiceContext::ServiceContextError)
    e.message == "`gh auth status` fails in the management slot's service session (as jpd, #{session}): You are not logged into any GitHub hosts.\n  #{remedy.call(@dir)}"

    Where
    os       | session                | remedy
    "darwin" | "the LaunchAgent's"    | ->(dir) { "the LaunchAgent cannot read jpd's login keychain: the job's credential is GH_TOKEN in #{dir}/.env — re-run `dev runner join` and give it the token when asked" }
    "linux"  | "the systemd unit's"   | ->(_dir) { "the unit runs as jpd with no keyring: log gh in with file storage — `gh auth login` writes /Users/jpd/.config/gh/hosts.yml when no keyring answers" }
  end

  test "a failure that printed nothing says so" do
    Given
    executor = SessionExecutor.new(failing: { ["gh", "auth", "status"] => "" })

    When
    context(executor: executor).check!

    Then
    e = raises(Dev::Fleet::ServiceContext::ServiceContextError)
    e.message.start_with?("`gh auth status` fails in the management slot's service session (as jpd, the LaunchAgent's): no output\n")
  end

  test "the dev the job is checked with is this checkout's own bin/dev" do
    Expect
    Dev::Fleet::ServiceContext::DEV_BIN == File.expand_path("../../../bin/dev", __dir__)
  end
end

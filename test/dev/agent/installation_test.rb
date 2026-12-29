# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/installation"
require "dev/agent/provider"
require "dev/runner_user"
require "fileutils"
require "support/recording_ui"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Agent::InstallationTest < Minitest::Test
  # The host rule's user, as the Where table names it (a Linux host).
  class FakeRunnerUser < Dev::RunnerUser
    def initialize
      super(name: "runner", home_of: ->(_user) { "/home/runner" }, brew: nil, path: "/opt/brew/bin", tap: nil, operator: "human", ui: RecordingUi.new)
    end
  end

  test "present? looks the provider's executable up on the PATH it was given: an executable file there is present, a non-executable or absent one is not" do
    Given "a bin dir holding an executable and a plain file"
    bin = Dir.mktmpdir("agent-bin-")
    FileUtils.touch(File.join(bin, "acme-agent"))
    FileUtils.chmod(0o755, File.join(bin, "acme-agent"))
    FileUtils.touch(File.join(bin, "plain"))
    empty_bin = Dir.mktmpdir("agent-empty-bin-")
    installation = Dev::Agent::Installation.new(path: "#{empty_bin}:#{bin}")

    Expect
    installation.present?(provider("acme-agent"))
    !installation.present?(provider("plain"))
    !installation.present?(provider("absent"))
    installation.present?(provider(File.join(bin, "acme-agent")))
    !Dev::Agent::Installation.new(path: "").present?(provider("acme-agent"))

    Cleanup
    FileUtils.rm_rf([bin, empty_bin])
  end

  test "converge! installs a missing command through the catalogue's line — as the runner user on a host with one, as the caller otherwise — under a step" do
    Given
    executor = RecordingExecutor.new(success: true)
    ui = RecordingUi.new
    bin = Dir.mktmpdir("agent-bin-")
    installation = Dev::Agent::Installation.new(path: bin, executor: executor)

    When
    installation.converge!(provider("acme-agent"), ui: ui, runner_user: runner_user)

    Then
    executor.commands == [argv]
    ui.rows == [[:step, "Installing the acme agent CLI#{who} (brew install acme-agent)", 0]]

    Cleanup
    FileUtils.rm_rf(bin)

    Where
    runner_user          | argv                                                                                                          | who
    nil                  | ["sh", "-c", "brew install acme-agent"]                                                                       | ""
    FakeRunnerUser.new   | ["sudo", "-u", "runner", "-H", "env", "-C", "/", "PATH=/opt/brew/bin", "sh", "-c", "brew install acme-agent"] | " as runner"
  end

  test "a command already present is a note, and nothing runs" do
    Given
    bin = Dir.mktmpdir("agent-bin-")
    FileUtils.touch(File.join(bin, "acme-agent"))
    FileUtils.chmod(0o755, File.join(bin, "acme-agent"))
    executor = RecordingExecutor.new(success: true)
    ui = RecordingUi.new

    When
    Dev::Agent::Installation.new(path: bin, executor: executor).converge!(provider("acme-agent"), ui: ui)

    Then
    executor.commands == []
    ui.rows == [[:note, "{{v}} agent provider acme: `acme-agent` is installed", 0]]

    Cleanup
    FileUtils.rm_rf(bin)
  end

  test "an install line exiting nonzero is the install's failure, naming the line" do
    Given
    bin = Dir.mktmpdir("agent-bin-")
    installation = Dev::Agent::Installation.new(path: bin, executor: RecordingExecutor.new(success: false))

    When
    installation.converge!(provider("acme-agent"), ui: RecordingUi.new)

    Then
    error = raises Dev::Agent::Installation::InstallFailedError
    error.message.include?("`brew install acme-agent` exited nonzero")

    Cleanup
    FileUtils.rm_rf(bin)
  end

  test "the real executor is a provisioning seam: the suite's guard refuses it" do
    When
    Dev::Agent::Installation::Executor.new.run("true")

    Then
    raises Dev::ProvisioningGuard::ForbiddenError
  end

  test "the real executor's run maps the exit status to a boolean" do
    Given "the production executor, the provisioning guard lifted — run is an install seam"
    previous = allow_provisioning
    executor = Dev::Agent::Installation::Executor.new

    Expect "success and failure map to booleans, and a missing binary is false"
    executor.run(RbConfig.ruby, "-e", "exit 0") == true
    executor.run(RbConfig.ruby, "-e", "exit 1") == false
    executor.run("definitely-not-a-command-#{Process.pid}") == false

    Cleanup
    restore_provisioning_guard(previous)
  end

  private

  class RecordingExecutor
    attr_reader :commands

    def initialize(success:)
      @success = success
      @commands = []
    end

    def run(*cmd)
      @commands << cmd
      @success
    end
  end

  def provider(executable)
    Dev::Agent::Provider.new(name: "acme", command: [executable, "acp"], install: "brew install acme-agent")
  end
end

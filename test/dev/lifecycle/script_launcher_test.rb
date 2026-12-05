# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "dev/project_shadowenv"
require "support/lifecycle_fixtures"
require "fileutils"
require "pathname"
require "tmpdir"

# The launcher over a real project root and real `shadowenv exec`: a root
# with no `.shadowenv.d` activates nothing, so the command runs as given;
# a root with a trusted one shows the activation reached the command.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ScriptLauncherTest < Minitest::Test
  include LifecycleFixtures

  test "the run: line runs at the project root with the build's axes and DEV_STAGE in its env, the words after `--` appended whole" do
    Given "a project whose run script records its env, cwd and arguments"
    root = Pathname(Dir.mktmpdir("script-launcher-"))
    project = root / "project"
    project.mkpath
    (project / "run.sh").write(<<~SH)
      #!/bin/sh
      set -eu
      pwd > ran.txt
      echo "$DEV_TARGET $DEV_PLATFORM $DEV_CONFIG" >> ran.txt
      echo "$DEV_STAGE" >> ran.txt
      echo "${DEV_INSTALL:-unset} ${DEV_ARTIFACT:-unset}" >> ran.txt
      for arg; do echo "[$arg]" >> ran.txt; done
    SH
    launcher = Dev::Lifecycle::ScriptLauncher.new(command: "sh ./run.sh", project_root: project)
    stage = root / "store/cellbound-3d-win64-dev/stage"

    When
    launcher.launch(target("cellbound-3d-win64-dev"), stage, ["-NullRHI", "-ExecCmds=Automation RunTests Snappy", ""])

    Then "no alias and no artifact key: the run contract is the axes and the stage; each word arrived as one"
    (project / "ran.txt").read.lines.map(&:chomp) == [
      project.realpath.to_s, "cellbound-3d win64 dev", stage.to_s, "unset unset",
      "[-NullRHI]", "[-ExecCmds=Automation RunTests Snappy]", "[]",
    ]
    launcher.command == "sh ./run.sh"
    launcher.to_s == "sh ./run.sh"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "an axis the target does not declare is absent from the env, so a script's `set -u` sees it missing" do
    Given
    root = Pathname(Dir.mktmpdir("script-launcher-"))
    launcher = Dev::Lifecycle::ScriptLauncher.new(command: "env > env.txt", project_root: root)

    When
    launcher.launch(target("rspock"), root / "stage", [])

    Then
    keys = (root / "env.txt").read.lines.map { |line| line.split("=", 2).first }
    keys.include?("DEV_TARGET")
    keys.include?("DEV_STAGE")
    !keys.include?("DEV_PLATFORM")
    !keys.include?("DEV_CONFIG")

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the command runs under the project's activation: a trusted .shadowenv.d at the search root reaches it" do
    Given "a project whose shadowenv exports one marker, trusted"
    root = Pathname(Dir.mktmpdir("script-launcher-"))
    shadowenv = Dev::ProjectShadowenv.new(root, inside: false)
    shadowenv.dir.mkpath
    (shadowenv.dir / "100_marker.lisp").write(%{(env/set "DEV_LAUNCH_MARKER" "activated")\n})
    system("shadowenv", "trust", chdir: root.to_s, out: File::NULL, err: File::NULL)
    launcher = Dev::Lifecycle::ScriptLauncher.new(command: %(echo "${DEV_LAUNCH_MARKER:-none}" > marker.txt), project_root: root, shadowenv: shadowenv)

    When
    launcher.launch(target("rspock"), root / "stage", [])

    Then
    (root / "marker.txt").read == "activated\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a command exiting nonzero is a LaunchFailedError carrying its status, named with the command and the build" do
    Given
    root = Pathname(Dir.mktmpdir("script-launcher-"))
    launcher = Dev::Lifecycle::ScriptLauncher.new(command: "exit 3", project_root: root)

    When
    launcher.launch(target("cellbound-3d-server-linux64-dev"), root / "stage", [])

    Then
    error = raises(Dev::Lifecycle::ScriptLauncher::LaunchFailedError)
    error.message == "run script `exit 3` for cellbound-3d-server-linux64-dev exited 3"
    error.exit_status == 3

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a command a signal killed carries the shell's 128 + signal as its status" do
    Given
    root = Pathname(Dir.mktmpdir("script-launcher-"))
    launcher = Dev::Lifecycle::ScriptLauncher.new(command: "kill -TERM $$", project_root: root)

    When
    launcher.launch(target("rspock"), root / "stage", [])

    Then
    error = raises(Dev::Lifecycle::ScriptLauncher::LaunchFailedError)
    error.message == "run script `kill -TERM $$` for rspock was killed by signal 15"
    error.exit_status == 128 + 15

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a project root that does not exist is a spawn error, not a launch failure" do
    Given
    root = Pathname(Dir.mktmpdir("script-launcher-"))
    launcher = Dev::Lifecycle::ScriptLauncher.new(command: "true", project_root: root / "nonexistent")

    When
    launcher.launch(target("rspock"), root / "stage", [])

    Then
    error = raises(Dev::Lifecycle::Shell::SpawnError)
    error.message.include?((root / "nonexistent").to_s)

    Cleanup
    FileUtils.rm_rf(root)
  end
end

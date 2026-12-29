# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/job_identity/in_container"
require "support/recorded_bootstrap_executor"
require "fileutils"
require "support/recording_ui"
require "tmpdir"

# plans#61: on a Linux host whose checkout pins an image, the project's
# container is the job identity — the dispatcher execs the agent into it as
# the runner user's ids. The adapter converges what the container writes
# through and nothing that would name a user on the host.
transform!(RSpock::AST::Transformation)
class Dev::JobIdentity::InContainerTest < Minitest::Test
  # The scratch dir the `bootstrap` helper's default paths live under,
  # one per test: the dirs a test names itself are its own to remove.
  def setup
    super
    @scratch = Dir.mktmpdir("job-in-container-")
  end

  def teardown
    FileUtils.rm_rf(@scratch)
    super
  end

  # The in-container adapter over a recorded executor for the `ai-agent`
  # identity: a tmp data root (its stat is canned by the executor), a tmp
  # systemd dir. No brew and no tap are taken: the identity has neither.
  def bootstrap(executor, data_root: Dir.mktmpdir("data-root-", @scratch), **kwargs)
    defaults = { user: "ai-agent", data_root: data_root, systemd_dir: Dir.mktmpdir("systemd-", @scratch) }
    Dev::JobIdentity::InContainer.new(executor: executor, ui: RecordingUi.new, **defaults.merge(kwargs))
  end

  test "converge! is a no-op when the runner user is in the group and the data root is shared" do
    Given "a host where the runner user is in the group and the root is cooperative"
    data_root = Dir.mktmpdir("data-root-")
    executor = converged_executor(data_root)

    When "converging"
    bootstrap(executor, data_root: data_root).converge!

    Then "nothing was mutated, and no probe asked after a user of the identity's name"
    executor.runs.empty?
    executor.probes.none? { |argv| argv == ["id", "-u", "ai-agent"] }

    Cleanup
    FileUtils.rm_rf(data_root)
  end

  # D6: no OS user, no sudoers edge — the container is the identity. The
  # one convergence left is the runner user's membership of the data
  # root's group, through which the container's writes land.
  test "converge! enrolls the runner user alone in the group — no useradd, no sudoers drop-in, no brew locks, no tap trust" do
    Given "a host with the group but nobody in it"
    data_root = Dir.mktmpdir("data-root-")
    executor = converged_executor(data_root, except_captures: [["id", "-nG", "runner"]])
    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, data_root: data_root, ui: ui).converge!

    Then
    executor.runs == [["sudo", "usermod", "-aG", "dev", "runner"]]
    ui.rows == [[:step, "Adding runner to the dev group", 0]]

    Cleanup
    FileUtils.rm_rf(data_root)
  end

  test "converge! creates the group when missing, then enrolls the runner user" do
    Given "a host without the group"
    data_root = Dir.mktmpdir("data-root-")
    executor = converged_executor(data_root, except_probes: [["getent", "group", "dev"]], except_captures: [["id", "-nG", "runner"]])

    When "converging"
    bootstrap(executor, data_root: data_root).converge!

    Then
    executor.runs == [["sudo", "groupadd", "-f", "dev"], ["sudo", "usermod", "-aG", "dev", "runner"]]

    Cleanup
    FileUtils.rm_rf(data_root)
  end

  test "converge! asserts the data root shared, never provisions it" do
    Given "a data root in another group"
    data_root = Dir.mktmpdir("data-root-")
    executor = RecordedBootstrapExecutor.new(
      probe_results: converged_probes,
      capture_results: converged_captures(data_root).merge(["stat", "-c", "%G %A", data_root] => "root drwxrwsr-x\n"),
    )

    When "converging"
    bootstrap(executor, data_root: data_root).converge!

    Then
    raises Dev::JobIdentity::Linux::DataRootNotSharedError
    executor.runs.empty?

    Cleanup
    FileUtils.rm_rf(data_root)
  end

  test "the identity is no OS user, its group members are the runner user alone, and it shares no brew prefix" do
    Given
    bs = bootstrap(RecordedBootstrapExecutor.new, runner_user: "svc")

    Expect
    !bs.os_user?
    bs.group_members == ["svc"]
    bs.shared_brew_prefix.nil?
    bs.brew_locks_dir.nil?
    bs.brew_locks_cooperative?
    bs.user == "ai-agent"
  end

  test "ensure_engine! converges nothing and says the in-container fact" do
    Given
    executor = RecordedBootstrapExecutor.new
    ui = RecordingUi.new
    bs = bootstrap(executor, ui: ui)

    When
    bs.ensure_engine!(cpus: 12, memory_gib: 24, disk_gib: 250)

    Then
    executor.runs.empty?
    executor.probes.empty?
    ui.rows == [[:note, Dev::JobIdentity::InContainer::IN_CONTAINER_FACT, 0]]
  end

  test "the engine facts read in-container: converged by construction, the fact naming no user, no edge, no engine" do
    Given
    bs = bootstrap(RecordedBootstrapExecutor.new)

    Expect
    bs.engine_converged?
    bs.engine_fact.start_with?("in-container: ")
    bs.engine_fact.include?("no OS user, no sudoers edge, no engine of its own")
  end

  # D5: the spawn in place of the user. ai-flow reads AI_FLOW_AGENT_USER →
  # sudo, AI_FLOW_AGENT_SPAWN=container → exec into the container, both →
  # fail closed; so the record carries exactly one.
  test "the service env names the container spawn, the group and the slot — and no user" do
    Expect
    bootstrap(RecordedBootstrapExecutor.new).service_env(3) == {
      "AI_FLOW_AGENT_SPAWN" => "container",
      "AI_FLOW_AGENT_GROUP" => "dev",
      "AI_FLOW_RUNNER_SLOT" => "3",
    }
    !bootstrap(RecordedBootstrapExecutor.new).service_env(3).key?("AI_FLOW_AGENT_USER")
  end

  test "the drop-in carries the service umask and the container spawn, one Environment= each" do
    Expect
    bootstrap(RecordedBootstrapExecutor.new).drop_in_content(2) == <<~CONF
      [Service]
      UMask=0002
      Environment=AI_FLOW_AGENT_SPAWN=container
      Environment=AI_FLOW_AGENT_GROUP=dev
      Environment=AI_FLOW_RUNNER_SLOT=2
    CONF
  end

  test "after_enroll! grants the _work tree and installs the spawn drop-in around a stop / daemon-reload / start" do
    Given "a freshly enrolled runner dir and an empty systemd dir"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF-agent.service\n")
    systemd_dir = Dir.mktmpdir("systemd-")
    work = File.join(runner_dir, "_work")
    drop_in = File.join(systemd_dir, "actions.runner.JPDuchesne-snappy.JPSFF-agent.service.d", "ai-flow-agent.conf")
    ui = RecordingUi.new

    When "converging the post-enrollment steps"
    bootstrap(executor, systemd_dir: systemd_dir, ui: ui).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then "the same _work grant as every slot's (the container writes it as the runner user, in the group), then the drop-in naming the spawn"
    ui.rows == [
      [:step, "Granting the dev group cooperative access to #{work}", 0],
      [:step, "Writing UMask 0002 + AI_FLOW_AGENT_SPAWN=container + AI_FLOW_AGENT_GROUP=dev + AI_FLOW_RUNNER_SLOT=1 into #{drop_in}", 0],
    ]
    executor.runs.first(4) == [
      ["sudo", "install", "-d", "-o", "runner", "-g", "dev", "-m", "2775", work],
      ["sudo", "chgrp", "-R", "dev", work],
      ["sudo", "chmod", "-R", "g+rwX", work],
      ["sudo", "find", work, "-type", "d", "-exec", "chmod", "g+s", "{}", "+"],
    ]
    executor.runs.fetch(4) == ["sudo", "./svc.sh", "stop", { chdir: runner_dir }]
    executor.runs.fetch(6).last == drop_in
    executor.runs.fetch(7) == ["sudo", "systemctl", "daemon-reload"]
    executor.runs.fetch(8) == ["sudo", "./svc.sh", "start", { chdir: runner_dir }]
    executor.runs.length == 9

    Cleanup
    FileUtils.rm_rf([runner_dir, systemd_dir])
  end

  # A slot the box served host-side before the checkout pinned an image
  # (or the reverse) carries the other adapter's drop-in: the content
  # differs, so it is rewritten and the service bounced.
  test "after_enroll! rewrites a drop-in a host-user register wrote for the slot" do
    Given "a drop-in naming AI_FLOW_AGENT_USER for this slot"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF-agent.service\n")
    systemd_dir = Dir.mktmpdir("systemd-")
    drop_in_dir = File.join(systemd_dir, "actions.runner.JPDuchesne-snappy.JPSFF-agent.service.d")
    FileUtils.mkdir_p(drop_in_dir)
    host_user = Dev::JobIdentity::Linux.new(user: "ai-agent", executor: executor, ui: RecordingUi.new, brew_executable: nil, tap: nil)
    File.write(File.join(drop_in_dir, "ai-flow-agent.conf"), host_user.drop_in_content(1))

    When "converging the post-enrollment steps"
    bootstrap(executor, systemd_dir: systemd_dir).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then
    executor.runs.include?(["sudo", "systemctl", "daemon-reload"])

    Cleanup
    FileUtils.rm_rf([runner_dir, systemd_dir])
  end

  test "after_enroll! leaves a drop-in already naming the spawn alone — the service is not bounced" do
    Given "a drop-in matching the desired content"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF-agent.service\n")
    systemd_dir = Dir.mktmpdir("systemd-")
    bs = bootstrap(executor, systemd_dir: systemd_dir)
    drop_in_dir = File.join(systemd_dir, "actions.runner.JPDuchesne-snappy.JPSFF-agent.service.d")
    FileUtils.mkdir_p(drop_in_dir)
    File.write(File.join(drop_in_dir, "ai-flow-agent.conf"), bs.drop_in_content(1))

    When "converging the post-enrollment steps"
    bs.after_enroll!(runner_dir: runner_dir, slot: 1)

    Then "only the _work grant ran"
    executor.runs.length == 4
    executor.runs.none? { |argv| argv.include?("systemctl") }

    Cleanup
    FileUtils.rm_rf([runner_dir, systemd_dir])
  end

  # Probes that answer converged: the group exists. Nothing asks after the
  # identity's user.
  def converged_probes
    { ["getent", "group", "dev"] => true }
  end

  # Captures that answer converged: the runner user in the group, the data
  # root shared.
  def converged_captures(data_root)
    {
      ["id", "-nG", "runner"] => "runner docker dev\n",
      ["stat", "-c", "%G %A", data_root] => "dev drwxrwsr-x\n",
    }
  end

  # A converged host, minus the probes/captures named — so each test
  # isolates one step.
  def converged_executor(data_root, except_probes: [], except_captures: [])
    RecordedBootstrapExecutor.new(
      probe_results: converged_probes.except(*except_probes),
      capture_results: converged_captures(data_root).except(*except_captures),
    )
  end
end

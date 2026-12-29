# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/operator_edge"
require "dev/privileged_steps"
require "support/recorded_bootstrap_executor"
require "support/recording_ui"

transform!(RSpock::AST::Transformation)
class Dev::OperatorEdgeTest < Minitest::Test
  PROBE = ["sudo", "-n", "cat", "/etc/sudoers.d/dev-fleet-operator"].freeze

  # The drop-in for operator `jpd` over runner user `runner`, enrollments
  # under both homes.
  CONTENT = <<~SUDOERS
    Defaults:jpd verifypw=any
    jpd ALL=(root) NOPASSWD:SETENV: /usr/bin/apt-get, /usr/bin/cat, /usr/bin/chgrp, /usr/bin/chmod, /usr/bin/chown, /usr/bin/curl, /usr/bin/find, /usr/sbin/groupadd, /usr/bin/install, /usr/bin/mkdir, /usr/bin/systemctl, /usr/sbin/useradd, /usr/sbin/usermod, /usr/sbin/visudo, /home/jpd/actions-runner*/svc.sh, /home/runner/actions-runner*/svc.sh
    jpd ALL=(runner) NOPASSWD:SETENV: ALL
  SUDOERS

  # The probe's boundary in RunnerSetup::Executor's shape: `[out, err, ok]`
  # for the one drop-in read, by what root prints — a refusal is `ok:
  # false` with sudo's complaint, as `sudo -n` answers without a rule.
  class ProbeExecutor
    attr_reader :calls

    def initialize(out: "", ok: true)
      @out = out
      @ok = ok
      @calls = []
    end

    def capture(*argv, chdir: nil)
      @calls << argv
      @ok ? [@out, "", true] : ["", "sudo: a password is required", false]
    end
  end

  def edge(executor: ProbeExecutor.new, steps: RecordedBootstrapExecutor.new, homes: ["/home/jpd", "/home/runner"])
    Dev::OperatorEdge.new(
      operator: "jpd", runner_user: "runner", homes: homes,
      steps: Dev::PrivilegedSteps.new(executor: steps, tty: false, purpose: "test"), executor: executor,
    )
  end

  test "the drop-in grants the operator dev's root steps by path and each home's svc.sh without a password, and the runner user whole; its session validates on those rules" do
    Expect
    edge(homes: ["/home/runner", "/home/jpd", "/home/jpd"]).content == CONTENT
    edge.content == CONTENT
    edge.operator == "jpd"
    Dev::OperatorEdge::PATH == "/etc/sudoers.d/dev-fleet-operator"
  end

  test "the edge is read back whole by `sudo -n cat` of the drop-in — one of its own commands: present exactly when root prints this content — #{what}" do
    Given
    executor = ProbeExecutor.new(out: out, ok: ok)
    the_edge = edge(executor: executor)

    Expect
    the_edge.probe_argv == PROBE
    the_edge.present? == present
    the_edge.converged?(out) == (present && ok)
    executor.calls == [PROBE]

    Where
    what                   | out                               | ok    | present
    "this content"         | CONTENT                           | true  | true
    "another dev's set"    | "jpd ALL=(root) NOPASSWD: ALL\n"  | true  | false
    "refused (no edge)"    | ""                                | false | false
  end

  test "ensure! leaves a present edge alone, saying so" do
    Given
    ui = RecordingUi.new
    steps = RecordedBootstrapExecutor.new

    When
    edge(executor: ProbeExecutor.new(out: CONTENT), steps: steps).ensure!(ui: ui)

    Then
    steps.runs == []
    ui.rows == [[:note, "{{v}} jpd's sudoers edge in place (/etc/sudoers.d/dev-fleet-operator)", 0]]
  end

  test "ensure! writes a missing or stale edge: the session opened, the content staged and visudo-checked, then installed root-owned 0440" do
    Given
    ui = RecordingUi.new
    steps = RecordedBootstrapExecutor.new
    the_edge = edge(executor: ProbeExecutor.new(ok: false), steps: steps)

    When
    the_edge.ensure!(ui: ui)

    Then "the session, visudo on the staging file, the install from it"
    steps.runs.length == 3
    steps.runs.fetch(0) == ["sudo", "-n", "-v"]
    steps.runs.fetch(1).first(4) == ["sudo", "visudo", "-c", "-f"]
    steps.runs.fetch(2) == ["sudo", "install", "-m", "0440", "-o", "root", steps.runs.fetch(1).fetch(4), "/etc/sudoers.d/dev-fleet-operator"]
    ui.rows == [[:step, "Installing jpd's sudoers edge (/etc/sudoers.d/dev-fleet-operator)", 0]]
  end

  test "ensure! raises and never installs when visudo rejects the drop-in" do
    Given
    steps = RecordedBootstrapExecutor.new(fail_matching: "visudo")

    When
    edge(executor: ProbeExecutor.new(ok: false), steps: steps).ensure!(ui: RecordingUi.new)

    Then
    raises(Dev::PrivilegedSteps::StepFailedError)
    steps.runs.none? { |run| run.include?("install") }
  end

  test "ensure! refuses without a session when sudo wants a password and there is no terminal" do
    Given
    steps = RecordedBootstrapExecutor.new(fail_matching: "-v")

    When
    edge(executor: ProbeExecutor.new(ok: false), steps: steps).ensure!(ui: RecordingUi.new)

    Then
    raises(Dev::PrivilegedSteps::SudoRequiredError)
    steps.runs == [["sudo", "-n", "-v"]]
  end
end

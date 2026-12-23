# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"

# The in-process executor against real subprocesses and real lock files:
# a fake `dev` script records how it was run and exits as the test
# scripted, holding while a `hold` file exists.
transform!(RSpock::AST::Transformation)
class Dev::Plan::InProcessExecutorTest < Minitest::Test
  Run = Dev::Plan::Run
  REPO = "d3mlabs/demo"
  OTHER = "d3mlabs/other"
  POLL = 0.05

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  def dispatch(node: "demo#7", plan: "demo#1", bases: [], model: nil)
    Dev::Plan::Dispatch.new(
      plan: ref(plan), node: node && ref(node), bases: bases, requester: "operator", id: Dev::Plan::Dispatch.mint_id,
      model: model, runner: "local",
    )
  end

  # A checkout for REPO (the driver's own) and one for OTHER under the
  # `dev clone` layout — real repositories, read for their common dir —
  # a fake `dev`, a locks dir — all under `dir`. Returns [executor, fake]
  # where `fake` is where the script records. The script leaves a
  # worktree at the node's path when a `keep-worktree` file exists, as a
  # failed pass does.
  def build_env(dir, jobs: 1)
    project = Pathname(dir) / "repo"
    search_root = Pathname(dir) / "src"
    other = search_root / "github.com" / "d3mlabs" / "other"
    [project, other].each { |checkout| system("git", "init", "-q", checkout.to_s, exception: true) }
    fake = Pathname(dir) / "fake"
    FileUtils.mkdir_p(fake)
    script = fake / "dev"
    script.write(<<~SH)
      #!/bin/sh
      printf '%s\\n' "$*" > "#{fake}/argv.$DEV_PLAN_DISPATCH_ID"
      pwd -P > "#{fake}/cwd.$DEV_PLAN_DISPATCH_ID"
      env | grep -e '^DEV_PLAN_' -e '^__shadowenv_data' | sort > "#{fake}/env.$DEV_PLAN_DISPATCH_ID"
      if [ -f "#{fake}/keep-worktree" ]; then mkdir -p ".git/dev/worktrees/${DEV_PLAN_NODE##*#}"; fi
      while [ -f "#{fake}/hold" ]; do sleep 0.02; done
      if [ -f "#{fake}/exit" ]; then exit "$(cat "#{fake}/exit")"; fi
      exit 0
    SH
    script.chmod(0o755)
    checkouts = Dev::Plan::Checkouts.new(project_root: project, origin_repo: REPO, search_root: search_root)
    # The children's output lands on a real file: Process.spawn needs a descriptor.
    err = File.open(File.join(dir, "children.log"), "w")
    executor = Dev::Plan::InProcessExecutor.new(
      checkouts: checkouts, jobs: jobs, dev: [script.to_s], locks_dir: Pathname(dir) / "locks", err: err, poll_interval: POLL,
    )
    [executor, fake]
  end

  def recorded(fake, kind, dispatch)
    (fake / "#{kind}.#{dispatch.id}").read
  end

  test "dispatch runs the node's pass in its repo's checkout, the dispatch on the environment, the harness's shadowenv record removed" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    dispatched = dispatch(node: "other#7", bases: ["ai/5-base"])

    When
    run = executor.dispatch(dispatched)
    executor.wait

    Then "the run is local, named by the dispatch id, and ends in success"
    run == Run.new(status: Run::Status::InProgress, outcome: nil, url: "local:#{dispatched.id}")
    executor.status([dispatched.node]) == { dispatched.node => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Success, url: "local:#{dispatched.id}") }
    !executor.in_flight?
    recorded(fake, "argv", dispatched) == "plan build-node d3mlabs/demo#1 d3mlabs/other#7\n"
    recorded(fake, "cwd", dispatched).chomp == File.realpath(File.join(dir, "src", "github.com", "d3mlabs", "other"))
    recorded(fake, "env", dispatched) == <<~ENV
      DEV_PLAN_BASES=ai/5-base
      DEV_PLAN_DISPATCH_ID=#{dispatched.id}
      DEV_PLAN_DRIVER_RUN=
      DEV_PLAN_MODEL=
      DEV_PLAN_NODE=d3mlabs/other#7
      DEV_PLAN_PLAN=d3mlabs/demo#1
      DEV_PLAN_REQUESTER=operator
    ENV

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a child exiting #{code} is a run that #{label}, carrying no worktree when the pass left none" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    (fake / "exit").write(code.to_s)
    dispatched = dispatch

    When
    executor.dispatch(dispatched)
    executor.wait

    Then
    executor.status([dispatched.node]).fetch(dispatched.node) ==
      Run.new(status: Run::Status::Completed, outcome: outcome, url: "local:#{dispatched.id}", worktree: nil)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    code | label                        | outcome
    0    | "succeeded"                  | Run::Outcome::Success
    75   | "could not take its turn"    | Run::Outcome::Busy
    1    | "failed"                     | Run::Outcome::Failure
  end

  test "a failed child that kept its worktree under the node repo's common dir has it on the run, read back once the child ended" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    (fake / "exit").write("1")
    FileUtils.touch(fake / "keep-worktree")
    dispatched = dispatch(node: "other#7")

    When
    in_flight = executor.dispatch(dispatched)
    executor.wait

    Then
    in_flight.worktree.nil?
    executor.status([dispatched.node]).fetch(dispatched.node).worktree ==
      Pathname(dir) / "src" / "github.com" / "d3mlabs" / "other" / ".git" / "dev" / "worktrees" / "7"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver runs `dev plan build` in the driver's own checkout, --local --yes, the jobs and model carried" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir, jobs: 3)
    dispatched = dispatch(node: nil, plan: "demo#4", model: "opus")

    When
    executor.dispatch(dispatched)
    executor.wait

    Then
    recorded(fake, "argv", dispatched) == "plan build d3mlabs/demo#4 --local --yes --jobs 3 --model opus\n"
    recorded(fake, "cwd", dispatched).chomp == File.realpath(File.join(dir, "repo"))
    recorded(fake, "env", dispatched).include?("DEV_PLAN_MODEL=opus\n")
    executor.status([dispatched.plan]).fetch(dispatched.plan).outcome == Run::Outcome::Success

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "--jobs caps what runs at once: the rest queue, each starting as one finishes" do
    Given "children that hold until told"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir, jobs: 1)
    FileUtils.touch(fake / "hold")
    first = dispatch(node: "demo#7")
    second = dispatch(node: "demo#8")

    When "both are dispatched; then the hold lifts and the first ends"
    first_run = executor.dispatch(first)
    second_run = executor.dispatch(second)
    in_flight_while_held = executor.in_flight?
    second_started_while_held = (fake / "argv.#{second.id}").exist?
    FileUtils.rm_f(fake / "hold")
    executor.wait
    after_first = executor.status([first.node, second.node]).transform_values(&:status)
    executor.wait

    Then "the first ran while the second queued; the second started as the first ended, and one more wait ended it"
    first_run.status == Run::Status::InProgress
    second_run.status == Run::Status::Queued
    in_flight_while_held
    !second_started_while_held
    after_first == { first.node => Run::Status::Completed, second.node => Run::Status::InProgress }
    executor.status([second.node]).fetch(second.node).outcome == Run::Outcome::Success
    !executor.in_flight?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a node whose lock another driver holds is read as running and not started; its release ends the wait" do
    Given "another process's lock on the node"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    dispatched = dispatch(node: "demo#7")
    locks = Pathname(dir) / "locks"
    FileUtils.mkdir_p(locks)
    foreign = File.open(locks / "d3mlabs--demo--7.lock", File::RDWR | File::CREAT, 0o644)
    foreign.flock(File::LOCK_EX)

    When "it is dispatched here; then the other driver lets go"
    run = executor.dispatch(dispatched)
    status_while_held = executor.status([dispatched.node]).fetch(dispatched.node)
    in_flight_while_held = executor.in_flight?
    foreign.flock(File::LOCK_UN)
    foreign.close
    executor.wait

    Then "no child ran and the node read as another driver's run; after the release nothing is in flight and " \
         "the executor knows no run for the node — the store says what it became"
    run == Run.new(status: Run::Status::InProgress, outcome: nil, url: Dev::Plan::InProcessExecutor::FOREIGN_RUN_URL)
    !(fake / "argv.#{dispatched.id}").exist?
    status_while_held.url == Dev::Plan::InProcessExecutor::FOREIGN_RUN_URL
    in_flight_while_held
    !executor.in_flight?
    executor.status([dispatched.node]) == {}

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "status reads a lock held by another driver for a node this executor never dispatched" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _fake = build_env(dir)
    locks = Pathname(dir) / "locks"
    FileUtils.mkdir_p(locks)
    foreign = File.open(locks / "d3mlabs--demo--9.lock", File::RDWR | File::CREAT, 0o644)
    foreign.flock(File::LOCK_EX)

    Expect "the held node is running, an unlocked one unknown"
    executor.status([ref("demo#9"), ref("demo#10")]).transform_values(&:status) == { ref("demo#9") => Run::Status::InProgress }

    Cleanup
    foreign&.close
    FileUtils.rm_rf(dir)
  end

  test "dispatching a node already in flight answers its run without a second child" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    FileUtils.touch(fake / "hold")
    first = dispatch(node: "demo#7")
    again = dispatch(node: "demo#7")

    When
    first_run = executor.dispatch(first)
    again_run = executor.dispatch(again)

    Then
    again_run == first_run
    !(fake / "argv.#{again.id}").exist?

    Cleanup
    FileUtils.rm_f(File.join(dir, "fake", "hold"))
    executor&.wait
    FileUtils.rm_rf(dir)
  end

  test "a node of a repo with no checkout here is not runnable, and dispatching it anyway is refused naming the clone" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _fake = build_env(dir)

    Expect
    executor.runnable?(REPO)
    executor.runnable?(OTHER)
    !executor.runnable?("d3mlabs/absent")
    error = assert_raises(Dev::Plan::InProcessExecutor::NoCheckoutError) { executor.dispatch(dispatch(node: "absent#3")) }
    error.message == "d3mlabs/absent has no checkout on this machine — `dev clone d3mlabs/absent` first"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a child runs as this dev's own bin/dev — the code that drives it, not whatever `dev` PATH finds — and the pass's `dev up` spawns the same way" do
    Expect
    Dev::Plan::ChildDev::OWN_DEV == [File.expand_path("../../../bin/dev", __dir__)]
    File.executable?(Dev::Plan::ChildDev::OWN_DEV.fetch(0))
    Dev::Plan::InProcessExecutor::OWN_DEV.equal?(Dev::Plan::ChildDev::OWN_DEV)
    Dev::Plan::ChildDev::SCRUBBED_ENV == { "__shadowenv_data" => nil }
  end

  test "the locks live under $XDG_STATE_HOME when set, else ~/.local/state" do
    Expect
    Dev::Plan::InProcessExecutor.default_locks_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-locks")
    Dev::Plan::InProcessExecutor.default_locks_dir(env: { "XDG_STATE_HOME" => "" }) == Pathname(Dir.home) / ".local/state/dev/plan-locks"
    Dev::Plan::InProcessExecutor.default_locks_dir(env: {}) == Pathname(Dir.home) / ".local/state/dev/plan-locks"
  end
end

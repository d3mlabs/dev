# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan/driver_process"

# The driver's process as the watcher holds it (dev#1161): spawned into
# its own group with its streams placed, read for its end, interrupted
# as a group or alone. Real children, shell one-liners.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DriverProcessTest < Minitest::Test
  # A child that reports its group, both its streams and its stdin, then
  # ends as told.
  REPORTER = 'echo "pgid=$(ps -o pgid= -p $$ | tr -d " ")"; echo err >&2; echo "stdin=$(cat | wc -c | tr -d " ")"; exit ${1:-0}'

  def spawn(dir, *args, env: {})
    Dev::Plan::DriverProcess.spawn(
      argv: ["sh", "-c", REPORTER, "reporter", *args], env: env, dir: Pathname(dir) / "20261224T100000Z-0001", chdir: Pathname(dir),
    )
  end

  test "spawn makes the record's directory, opens its log fresh, and starts the child leading its own group with stdin on the null device, stdout and stderr in the log" do
    Given "a directory the record does not exist under yet, with an old log to be replaced"
    dir = Dir.mktmpdir("dev-plan-driver-")
    FileUtils.mkdir_p(File.join(dir, "20261224T100000Z-0001"))
    File.write(File.join(dir, "20261224T100000Z-0001", "driver.log"), "stale\n")

    When
    driver = spawn(dir, "3", env: { "DEV_PLAN_BUILDS_DIR" => dir })
    running = driver.exit_status
    status = driver.wait

    Then
    driver.log_path == Pathname(dir) / "20261224T100000Z-0001" / "driver.log"
    driver.log_path.read == "pgid=#{driver.pid}\nerr\nstdin=0\n"
    running.nil?
    status.exitstatus == 3
    driver.exited?
    driver.exit_status.equal?(status)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "interrupt sends the stop to the group the driver leads; a driver leading no group — a sub-plan's, in its parent's — is signalled alone; one already gone is nothing" do
    Given "a leader and a plain child in this process's group, both sleeping"
    dir = Dir.mktmpdir("dev-plan-driver-")
    leader = Dev::Plan::DriverProcess.spawn(argv: ["sleep", "30"], env: {}, dir: Pathname(dir) / "20261224T100000Z-0002", chdir: Pathname(dir))
    plain = Process.spawn("sleep", "30", in: File::NULL, out: File::NULL)
    gone = Process.spawn("true").tap { |pid| Process.wait(pid) }

    When "each is interrupted, the gone one last — which raises nothing"
    leader.interrupt
    Dev::Plan::DriverProcess.interrupt(plain)
    _pid, plain_status = Process.wait2(plain)
    leader_status = leader.wait
    Dev::Plan::DriverProcess.new(pid: gone, log_path: Pathname(dir) / "none.log").interrupt

    Then "both ended on the interrupt; this process, the plain child's group leader, felt nothing"
    leader_status.termsig == Signal.list.fetch("INT")
    plain_status.termsig == Signal.list.fetch("INT")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "interrupt by pid on a process that is gone is the system's refusal, for stop to name" do
    Given
    gone = Process.spawn("true").tap { |pid| Process.wait(pid) }

    When
    Dev::Plan::DriverProcess.interrupt(gone)

    Then
    raises Errno::ESRCH
  end
end

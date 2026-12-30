# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan/child_processes"

# The passes' children as the executor reaches them: spawned with their
# streams and their lock placed, looked at for their end, interrupted,
# reaped. Real children, shell one-liners.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ChildProcessesTest < Minitest::Test
  # A child that reports where it runs, an environment variable, both its
  # streams and whether the lock's descriptor reached it, then ends as told.
  REPORTER = 'pwd -P; echo "mark=$MARK"; echo err >&2; if [ -e "/dev/fd/$LOCK_FD" ]; then echo lock=held; else echo lock=none; fi; exit ${1:-0}'

  def setup
    @dir = Dir.mktmpdir("dev-plan-child-")
    @lock = File.open(File.join(@dir, "node.lock"), File::RDWR | File::CREAT, 0o644)
    @children = Dev::Plan::ChildProcesses.new
  end

  def teardown
    @lock.close
    FileUtils.rm_rf(@dir)
    super
  end

  # Start `argv` with both streams on `out.log` under the test's dir and the lock's number on its environment.
  def spawn(*argv, env: {})
    out = File.open(File.join(@dir, "out.log"), File::WRONLY | File::CREAT | File::TRUNC)
    @children.spawn(env: env.merge("LOCK_FD" => @lock.fileno.to_s), argv: argv, chdir: Pathname(@dir), out: out, lock: @lock)
  ensure
    out&.close
  end

  test "spawn starts the child in the directory, the environment on top of this process's, both streams on `out`, the lock's descriptor inherited; wait is how it ended" do
    When
    pid = spawn("sh", "-c", REPORTER, "reporter", "3", env: { "MARK" => "x" })
    status = @children.wait(pid)

    Then
    File.read(File.join(@dir, "out.log")) == "#{File.realpath(@dir)}\nmark=x\nerr\nlock=held\n"
    status.exitstatus == 3
  end

  test "exit_status is nil while the child runs; interrupt ends it as Ctrl-C would, and wait reaps it" do
    Given "a child that holds"
    pid = spawn("sleep", "30")

    When
    running = @children.exit_status(pid)
    @children.interrupt(pid)
    status = @children.wait(pid)

    Then
    running.nil?
    status.termsig == Signal.list.fetch("INT")
  end

  test "exit_status is how an ended child ended, once it has" do
    Given
    pid = spawn("sh", "-c", "exit 4")

    When "looked at until it has ended"
    status = nil
    status = @children.exit_status(pid) while status.nil?

    Then
    status.exitstatus == 4
  end
end

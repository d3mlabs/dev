# typed: false
# frozen_string_literal: true

require "pathname"
require "dev/plan/child_processes"
require "support/exit_statuses"

# The passes' children as a test scripts them, in place of
# `Dev::Plan::ChildProcesses`: `spawn` records what each child was
# started with and hands out pids in order, from 4201; a child runs
# until the test ends it (`ends`), and `interrupt` ends it as a pass
# dying on Ctrl-C does (exit 130). Nothing runs: what a child would
# write to its log, the test writes.
class ScriptedChildren < Dev::Plan::ChildProcesses
  include ExitStatuses
  # The real status a code ends with, under a name of its own: the
  # role's `exit_status(pid)` takes the helper's below.
  alias exited_with exit_status
  private :exited_with

  FIRST_PID = 4201
  # What a pass ends with on Ctrl-C (`dev plan build-node` is a Ruby, which dies on the signal).
  INTERRUPTED_EXIT = 130

  # What a child was started with: its pid, environment, command line,
  # directory, the path of the log its streams went to, and the number
  # of the lock's descriptor in the executor.
  Spawn = Struct.new(:pid, :env, :argv, :chdir, :log, :lock_fd, keyword_init: true)

  # @return [Array<Spawn>] every child started, in order
  attr_reader :spawned
  # @return [Array<Integer>] the pids interrupted, in order
  attr_reader :interrupted

  def initialize
    super
    @spawned = []
    @interrupted = []
    @ended = {}
  end

  def spawn(env:, argv:, chdir:, out:, lock:)
    pid = FIRST_PID + @spawned.size
    @spawned << Spawn.new(pid: pid, env: env, argv: argv, chdir: chdir, log: Pathname(out.path), lock_fd: lock.fileno)
    pid
  end

  def interrupt(pid)
    @interrupted << pid
    ends(pid, code: INTERRUPTED_EXIT)
  end

  def exit_status(pid)
    @ended[pid]
  end

  def wait(pid)
    @ended.fetch(pid)
  end

  # End the child as the test scripts it.
  #
  # @param pid [Integer]
  # @param code [Integer] its exit code
  # @return [void]
  def ends(pid, code:)
    @ended[pid] = exited_with(code)
    nil
  end

  # The child a dispatch started, by the dispatch id on its environment.
  #
  # @param dispatch [#id]
  # @return [Spawn]
  # @raise [KeyError] no child of that dispatch
  def of(dispatch)
    @spawned.find { |spawn| spawn.env["DEV_PLAN_DISPATCH_ID"] == dispatch.id } || raise(KeyError, "no child of dispatch #{dispatch.id}")
  end
end

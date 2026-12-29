# typed: false
# frozen_string_literal: true

require "pathname"
require "dev/plan/children"
require "support/captured_status"

# The `Dev::Plan::Children` role in this process (dev#1271): what a test
# of the in-process executor stands where a pass's child would be. Each
# start is recorded — the argv, env, checkout, log and lock the executor
# decided on — and answered with a child that plays a script, one step
# per look at its exit status: a String is bytes the child writes to its
# log, a Proc is something it does, `:hold` is the child holding until
# the test releases it, an Integer is the code it exits with. The script
# is the block's answer to each start, or the pass every child says by
# default: it begins, it ends, it succeeds.
class FakeChildren
  include Dev::Plan::Children

  # What the executor asked a start for: `lock_path` and `lock_fileno`
  # are the lock's as it was handed over, read at the start since the
  # executor closes it at the pass's end. `ref` is the node's, or the
  # plan's for a sub-plan's driver, off the environment the child got.
  Start = Struct.new(:argv, :env, :chdir, :log_path, :lock_path, :lock_fileno, keyword_init: true) do
    def ref
      node = env.fetch("DEV_PLAN_NODE", "")
      node.empty? ? env.fetch("DEV_PLAN_PLAN") : node
    end

    def dispatch_id
      env.fetch("DEV_PLAN_DISPATCH_ID")
    end
  end

  attr_reader :starts, :children

  # @yieldparam start [Start]
  # @yieldreturn [Array] the child's steps; nil for the default pass
  def initialize(&script)
    @script = script
    @starts = []
    @children = []
    @hold_lifted = false
  end

  class << self
    # The steps of a pass that says it begins, holds when told, says it ends, and exits with `code`.
    #
    # @param ref [String]
    # @param code [Integer]
    # @param hold [Boolean]
    # @return [Array]
    def pass_of(ref, code: 0, hold: false)
      ["pass of #{ref} begins\n", *(hold ? [:hold] : []), "pass of #{ref} ends\n", code]
    end
  end

  def start(argv:, env:, chdir:, log:, lock:)
    started = Start.new(argv: argv, env: env, chdir: chdir, log_path: Pathname(log.path), lock_path: Pathname(lock.path), lock_fileno: lock.fileno)
    @starts << started
    steps = (@script && @script.call(started)) || FakeChildren.pass_of(started.ref)
    child = FakeChild.new(steps, log_path: started.log_path)
    child.release if @hold_lifted
    @children << child
    child
  end

  # @param dispatch [Dev::Plan::Dispatch]
  # @return [Start, nil] the start of the dispatch's child, once started
  def start_of(dispatch)
    @starts.find { |started| started.dispatch_id == dispatch.id }
  end

  # @param dispatch [Dev::Plan::Dispatch]
  # @return [Boolean] whether the dispatch's child started
  def started?(dispatch)
    !start_of(dispatch).nil?
  end

  # The hold lifts: every child holding goes on, and one started from
  # now on never holds — as a hold file removed reads to every child.
  #
  # @return [void]
  def release
    @hold_lifted = true
    @children.each(&:release)
  end

  # One scripted child: its pid this process's, since nothing of the
  # executor's is a process fact once the role stands in front of it.
  class FakeChild
    include Dev::Plan::Child

    # What a child blocked on its hold would do under `wait`: nothing, ever — said instead.
    class HeldUnderWaitError < StandardError; end

    attr_reader :pid

    # @param steps [Array]
    # @param log_path [Pathname] the log the executor opened for it
    def initialize(steps, log_path:)
      @steps = steps.dup
      @log_path = log_path
      @pid = Process.pid
      @status = nil
      @released = false
    end

    def exit_status
      advance
      @status
    end

    def wait
      advance until @status || held?
      raise HeldUnderWaitError, "the child holds and nothing will release it under a blocking wait" if @status.nil?

      @status
    end

    # Ctrl-C ends the child as it ends a pass: at once, by the signal.
    def interrupt
      @status ||= CapturedStatus.of(:interrupted)
    end

    # @return [void]
    def release
      @released = true
    end

    # @return [Boolean] whether the child has ended
    def ended?
      !@status.nil?
    end

    private

    # @return [Boolean] whether the child sits at a hold nothing has released
    def held?
      @steps.first == :hold && !@released
    end

    # One step of the script, unless the child ended or holds.
    #
    # @return [void]
    def advance
      return if @status || held?

      step = @steps.shift
      case step
      when nil then @status = CapturedStatus.of(0)
      when :hold then advance
      when String then File.open(@log_path, "ab") { |log| log.write(step) }
      when Proc then step.call
      when Integer then @status = CapturedStatus.of(step)
      end
    end
  end
end unless defined?(FakeChildren)

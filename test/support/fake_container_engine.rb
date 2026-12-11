# typed: false
# frozen_string_literal: true

require "dev/container_engine"

# A recording ContainerEngine for tests: the docker CLI is a true boundary,
# so tests fake the engine (argv in, scripted result out) instead of stubbing
# Kernel#system. A real ContainerEngine subclass so typed seams accept it.
#
#   engine = FakeContainerEngine.new { |args| args.first != "pull" }
#   engine.runs      # => every run's docker args (after the prefix)
#   engine.run_stdins # => what each run read off its `in:` (nil when none)
#   engine.captures  # => every capture's docker args
#   engine.execs     # => every exec_into's docker args (the process stays)
class FakeContainerEngine < Dev::ContainerEngine
  attr_reader :runs, :run_envs, :run_stdins, :captures, :execs, :exec_envs

  # @param local_mounts [Boolean] what #local_mounts? answers
  # @param capture_result [String, Proc] stdout for capture calls (a proc
  #   receives the args and returns the stdout for that call)
  # @param kind [Symbol] the engine kind to report (default :fake; pass a
  #   real kind when the code under test branches on it)
  # @param run_handler [Proc, nil] decides each run's boolean result from its
  #   args; defaults to always succeeding
  def initialize(local_mounts: true, capture_result: "", kind: :fake, &run_handler)
    super(kind: kind)
    @local_mounts = local_mounts
    @capture_result = capture_result
    @run_handler = run_handler || ->(_args) { true }
    @runs = []
    @run_envs = []
    @run_stdins = []
    @captures = []
    @execs = []
    @exec_envs = []
  end

  # Consumes `in:` as a child process would, so a caller that pipes a
  # secret on stdin can be checked without the secret ever touching argv.
  def run(args, env: {}, **opts)
    status(args, env:, **opts).zero?
  end

  # The handler's verdict as an exit status: a boolean reads as 0 / 1, an
  # Integer is the status itself (a test scripting the container's exit).
  def status(args, env: {}, **opts)
    @runs << args
    @run_envs << env
    @run_stdins << opts[:in]&.read
    verdict = @run_handler.call(args)
    return verdict if verdict.is_a?(Integer)

    verdict ? 0 : 1
  end

  def capture(args, env: {})
    @captures << args
    @capture_result.respond_to?(:call) ? @capture_result.call(args) : @capture_result
  end

  # Records the handover and returns: the real engine replaces the process.
  def exec_into(args, env: {})
    @execs << args
    @exec_envs << env
  end

  def local_mounts?
    @local_mounts
  end
end

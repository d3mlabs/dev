# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "../lifecycle/git"
require_relative "checkouts"
require_relative "child_dev"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "executor"
require_relative "issue_ref"
require_relative "node_checkout"
require_relative "run"

module Dev
  module Plan
    # The `Plan::Executor` that runs on this machine (plans#104's phase 2,
    # the `--local` driver): `dispatch` runs `dev plan build-node` in a
    # subprocess per node — this dev's own `bin/dev`, in the node repo's
    # checkout, the dispatch inputs on its environment under the stub's
    # `DEV_PLAN_*` names, so the pass reads them as it would in a job — or
    # `dev plan build` for a sub-plan's driver, up to `jobs` at once, the
    # rest queued — each node's pass in a worktree of its own, so two
    # nodes of one repo run side by side (dev#1143); `status`
    # is that subprocess; the lock is a flock per node under the state
    # dir, so two drivers on one machine converge on a node instead of
    # running it twice: the second finds the lock held and reads the node
    # as running. A completed run keeps its outcome for this process's
    # life (a failed node is not retried by this driver; a restarted one
    # re-derives) and, for a node's pass that failed, the worktree it
    # kept — read back from the checkout, for the tally to name. The
    # child's output lands on the driver's stderr, so a `--json` stream
    # on stdout stays clean.
    class InProcessExecutor < Executor
      extend T::Sig

      # The node repo has no checkout on this machine: `runnable?` said
      # so, and the driver should not have dispatched it.
      class NoCheckoutError < RuntimeError; end

      DEFAULT_JOBS = 1
      # How often a driver waiting on another driver's lock looks again.
      POLL_INTERVAL = 2.0
      # The dev a child runs as: this one, as every plan verb spawns it.
      OWN_DEV = ChildDev::OWN_DEV
      # The run URL's scheme for a run on this machine: `local:<dispatch id>`.
      LOCAL_SCHEME = "local:"
      # The run a foreign lock stands for: another driver on this machine
      # holds the node.
      FOREIGN_RUN_URL = T.let("#{LOCAL_SCHEME}another driver on this machine".freeze, String)
      # Where the per-node locks live under `$XDG_STATE_HOME` (`~/.local/state`).
      LOCKS_SUBDIRS = T.let(["dev", "plan-locks"].freeze, T::Array[String])

      # One dispatch this process owns, from acceptance to its exit.
      class Job
        extend T::Sig

        sig { returns(Dispatch) }
        attr_reader :dispatch

        # @return [File] the node's lock, held open until the run ends
        sig { returns(File) }
        attr_reader :lock

        sig { returns(Run::Status) }
        attr_accessor :status

        sig { returns(T.nilable(Run::Outcome)) }
        attr_accessor :outcome

        # @return [Pathname, nil] the worktree the pass kept, once it ended
        sig { returns(T.nilable(Pathname)) }
        attr_accessor :worktree

        sig { params(dispatch: Dispatch, lock: File).void }
        def initialize(dispatch:, lock:)
          @dispatch = dispatch
          @lock = lock
          @status = T.let(Run::Status::Queued, Run::Status)
          @outcome = T.let(nil, T.nilable(Run::Outcome))
          @worktree = T.let(nil, T.nilable(Pathname))
        end

        sig { returns(T::Boolean) }
        def in_flight?
          status != Run::Status::Completed
        end

        sig { returns(Run) }
        def run
          Run.new(status: status, outcome: outcome, url: "#{LOCAL_SCHEME}#{dispatch.id}", worktree: worktree)
        end
      end

      # @param checkouts [Checkouts] where each repo's checkout is
      # @param jobs [Integer] how many passes run at once
      # @param dev [Array<String>] the dev command a child runs as; this dev's own by default
      # @param locks_dir [Pathname] where the per-node locks live
      # @param err [IO] where the children's output lands
      # @param poll_interval [Float] seconds between looks at another driver's lock
      sig do
        params(
          checkouts: Checkouts, jobs: Integer, dev: T::Array[String], locks_dir: Pathname, err: IO, poll_interval: Float,
        ).void
      end
      def initialize(checkouts:, jobs: DEFAULT_JOBS, dev: OWN_DEV, locks_dir: self.class.default_locks_dir, err: $stderr,
        poll_interval: POLL_INTERVAL)
        super()
        @checkouts = checkouts
        @jobs = jobs
        @dev = dev
        @locks_dir = locks_dir
        @err = err
        @poll_interval = poll_interval
        @own = T.let({}, T::Hash[IssueRef, Job])
        @foreign = T.let({}, T::Hash[IssueRef, Pathname])
        @completions = T.let(Thread::Queue.new, Thread::Queue)
      end

      class << self
        extend T::Sig

        # @param env [Hash{String => String, nil}]
        # @return [Pathname] `$XDG_STATE_HOME/dev/plan-locks`
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def default_locks_dir(env: ENV.to_h)
          state_home = env["XDG_STATE_HOME"]
          base = state_home && !state_home.empty? ? Pathname(state_home) : Pathname(Dir.home) / ".local" / "state"
          LOCKS_SUBDIRS.reduce(base) { |path, segment| path / segment }
        end
      end

      sig { override.params(dispatch: Dispatch).returns(Run) }
      def dispatch(dispatch)
        ref = dispatch.node || dispatch.plan
        own = @own[ref]
        return own.run if own&.in_flight?

        lock = acquire(ref)
        if lock.nil?
          @foreign[ref] = lock_path(ref)
          return foreign_run
        end

        job = Job.new(dispatch: dispatch, lock: lock)
        @own[ref] = job
        pump
        job.run
      end

      sig { override.params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def status(refs)
        refs.to_h { |ref| [ref, run_of(ref)] }.compact
      end

      sig { override.params(owner_repo: String).returns(T::Boolean) }
      def runnable?(owner_repo)
        !@checkouts.locate(owner_repo).nil?
      end

      sig { override.returns(T::Boolean) }
      def in_flight?
        @own.values.any?(&:in_flight?) || !@foreign.empty?
      end

      sig { override.void }
      def wait
        return unless in_flight?

        loop do
          finished = T.cast(@completions.pop(timeout: @poll_interval), T.nilable([Job, Run::Outcome]))
          if finished
            job, outcome = finished
            job.status = Run::Status::Completed
            job.outcome = outcome
            job.worktree = kept_worktree(job.dispatch)
            job.lock.close
            pump
            return
          end
          return if release_foreign
        end
      end

      private

      # Start queued jobs while a slot is free.
      #
      # @return [void]
      sig { void }
      def pump
        queued = @own.values.select { |job| job.status == Run::Status::Queued }
        running = @own.values.count { |job| job.status == Run::Status::InProgress }
        queued.take([@jobs - running, 0].max).each { |job| start(job) }
      end

      # @param job [Job]
      # @return [void]
      # @raise [NoCheckoutError]
      sig { params(job: Job).void }
      def start(job)
        job.status = Run::Status::InProgress
        argv = argv_of(job.dispatch)
        options = { chdir: cwd_of(job.dispatch).to_s, out: @err, err: @err }
        pid = T.unsafe(Process).spawn(environment_of(job.dispatch), *argv, **options)
        Thread.new do
          _pid, status = Process.wait2(pid)
          @completions << [job, outcome_of(T.must(status))]
        end
      end

      # @param dispatch [Dispatch]
      # @return [Array<String>] `dev plan build-node <plan> <node>`, or
      #   `dev plan build <plan> --local --yes [--jobs N]` for a driver
      sig { params(dispatch: Dispatch).returns(T::Array[String]) }
      def argv_of(dispatch)
        node = dispatch.node
        model = dispatch.model
        verb = node ? ["build-node", dispatch.plan.to_s, node.to_s] : ["build", dispatch.plan.to_s, "--local", "--yes", "--jobs", @jobs.to_s]
        [*@dev, "plan", *verb, *(model ? ["--model", model] : [])]
      end

      # The dispatch inputs under the stub's `DEV_PLAN_*` names, the
      # harness's shadowenv record removed.
      #
      # @param dispatch [Dispatch]
      # @return [Hash{String => String, nil}]
      sig { params(dispatch: Dispatch).returns(T::Hash[String, T.nilable(String)]) }
      def environment_of(dispatch)
        env = ChildDev::SCRUBBED_ENV.dup
        dispatch.inputs.each do |input, value|
          name = DispatchWorkflow::INPUT_ENV[input]
          env[name] = value if name
        end
        env
      end

      # @param dispatch [Dispatch]
      # @return [Pathname] the node repo's checkout; the driver's own for a sub-plan
      # @raise [NoCheckoutError]
      sig { params(dispatch: Dispatch).returns(Pathname) }
      def cwd_of(dispatch)
        node = dispatch.node
        return @checkouts.project_root if node.nil?

        @checkouts.locate(node.owner_repo) ||
          raise(NoCheckoutError, "#{node.owner_repo} has no checkout on this machine — `dev clone #{node.owner_repo}` first")
      end

      # @param status [Process::Status]
      # @return [Run::Outcome] success, busy (the node job's busy exit), else failure
      sig { params(status: Process::Status).returns(Run::Outcome) }
      def outcome_of(status)
        return Run::Outcome::Success if status.success?
        return Run::Outcome::Busy if status.exitstatus == Run::BUSY_EXIT

        Run::Outcome::Failure
      end

      # The worktree a node's pass kept, read back from the checkout once
      # the child ended: the pass removes its worktree when its mark is a
      # PR or a closure, so one still there is a failed pass's. A driver's
      # run has none.
      #
      # @param dispatch [Dispatch]
      # @return [Pathname, nil]
      sig { params(dispatch: Dispatch).returns(T.nilable(Pathname)) }
      def kept_worktree(dispatch)
        node = dispatch.node
        return nil if node.nil?

        path = NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: cwd_of(dispatch))).worktree_path(node.number)
        path.directory? ? path : nil
      end

      # @param ref [IssueRef]
      # @return [Run, nil] the own job's run, a foreign lock's, or nothing
      sig { params(ref: IssueRef).returns(T.nilable(Run)) }
      def run_of(ref)
        own = @own[ref]
        return own.run if own
        return foreign_run if @foreign.key?(ref) || foreign_held?(ref)

        nil
      end

      sig { returns(Run) }
      def foreign_run
        Run.new(status: Run::Status::InProgress, outcome: nil, url: FOREIGN_RUN_URL)
      end

      # Take the node's lock, non-blocking.
      #
      # @param ref [IssueRef]
      # @return [File, nil] the held lock; nil when another process holds it
      sig { params(ref: IssueRef).returns(T.nilable(File)) }
      def acquire(ref)
        FileUtils.mkdir_p(@locks_dir)
        file = File.open(lock_path(ref), File::RDWR | File::CREAT, 0o644)
        return file if file.flock(File::LOCK_EX | File::LOCK_NB)

        file.close
        nil
      end

      # Whether another process holds the node's lock, remembering it when so.
      #
      # @param ref [IssueRef]
      # @return [Boolean]
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def foreign_held?(ref)
        path = lock_path(ref)
        return false unless path.exist?

        lock = acquire(ref)
        if lock
          lock.close
          false
        else
          @foreign[ref] = path
          true
        end
      end

      # Forget every foreign lock that has been released since.
      #
      # @return [Boolean] whether any was
      sig { returns(T::Boolean) }
      def release_foreign
        released = @foreign.keys.reject { |ref| foreign_held?(ref) }
        released.each { |ref| @foreign.delete(ref) }
        !released.empty?
      end

      # @param ref [IssueRef]
      # @return [Pathname] `<locks dir>/<owner>--<repo>--<n>.lock`
      sig { params(ref: IssueRef).returns(Pathname) }
      def lock_path(ref)
        @locks_dir / "#{ref.owner_repo.gsub("/", "--")}--#{ref.number}.lock"
      end
    end
  end
end

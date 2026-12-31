# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "set"
require "dev/plan/child_processes"
require_relative "../lifecycle/git"
require_relative "../ui"
require_relative "build_record"
require_relative "build_records"
require_relative "checkouts"
require_relative "child_dev"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "executor"
require_relative "issue_locks"
require_relative "issue_ref"
require_relative "node_checkout"
require_relative "run"

module Dev
  module Plan
    # The `Plan::Executor` that runs on this machine (plans#104's phase 2,
    # the `--local` driver): `dispatch` runs `dev plan build-node` in a
    # subprocess per node — this dev's own `bin/dev`, in the node repo's
    # checkout, the dispatch inputs on its environment under the stub's
    # `DEV_PLAN_*` names, so the pass reads them as it would in a job —
    # every queued job started
    # as it is dispatched, so the frontier runs at once as it does under
    # the dispatching executor, unless a `jobs` cap queues the rest
    # (dev#1153) — each node's pass in a worktree of its own, so two
    # nodes of one repo run side by side (dev#1143); `status`
    # is that subprocess. Two drivers on one machine converge on a node
    # instead of running it twice (plans#139, *a dispatch is found by
    # name*): `dispatch` reads the machine's run records for the node
    # first — a pass of it in flight under another live driver's record
    # is the node's run, answered as that driver recorded it, and
    # nothing is started — and the lock, a flock per node under the
    # state dir, is the backstop for the window between a dispatch and
    # its record: the second finds the lock held and reads the node as
    # running. A completed run keeps its outcome for this process's
    # life (a failed node is not retried by this driver; a restarted one
    # re-derives) and, for a node's pass that failed, the worktree it
    # kept — read back from the checkout, for the tally to name.
    #
    # The child never inherits the terminal (dev#1152): its stdout and
    # stderr are its log — the file itself, under the driver's build
    # record (dev#1155), so the pass's output outlives the driver as the
    # pass does (dev#1222) — which the driver follows on `wait`, each
    # line echoed through the driver's Ui inside a frame opened for the
    # passes running — titled `<ref>  <title>`, so the pass's `dev up`,
    # its agent stream and its notes all render nested under the
    # driver's frame, none at column 0 — and, in a frame holding several
    # passes, prefixed `<ref> │ ` so a reader can tell two interleaved
    # passes apart; a frame of one pass has no prefix, its title names
    # the pass. A frame holds the passes running when `wait` opened it
    # and closes when one of them ends — or when the driver's tick runs
    # out (dev#1178), the passes still running, so the driver re-derives
    # what GitHub shows by hand; the next `wait` opens the next frame
    # and the relay goes on. The frame ends with the child's exit; a
    # grandchild it left writing adds to the file, which the board's log
    # view reads whole.
    #
    # The log is what the board's log view follows and the tally names
    # beside a kept worktree. Every dispatch is a leaf's pass: one driver
    # drives the whole tree, and a sub-plan is derived, never started
    # (plans#139), so no child driver is ever spawned here.
    #
    # Each pass also leaves a run record beside its log (dev#1179): a
    # `<node number>.json` written at dispatch, when the child starts
    # and when it ends, so the pass's status and outcome are a fact of
    # the build dir and not of this process's memory. `status` answers
    # from memory for the passes this driver dispatched and, for every
    # other ref, from the newest run record of any build dir on the
    # machine — another driver's failed pass reads `failed` in this
    # driver's derivation, in a fresh board's, and in a restarted
    # driver's; a record left in flight by a driver that died reads as
    # abandoned — no run, said once naming the build dir — so the node
    # derives `ready` again.
    class InProcessExecutor < Executor
      extend T::Sig

      # The node repo has no checkout on this machine: `runnable?` said
      # so, and the driver should not have dispatched it.
      class NoCheckoutError < RuntimeError; end

      # How often a driver waiting on another driver's lock looks again,
      # and the longest a pass's line waits in its log before it is shown.
      POLL_INTERVAL = 2.0
      # What waits the poll interval out.
      Sleeper = T.type_alias { T.proc.params(seconds: Numeric).void }
      DEFAULT_SLEEPER = T.let(->(seconds) { Kernel.sleep(seconds) }, Sleeper)
      # What tells the time a wait's deadline is measured on.
      Clock = T.type_alias { T.proc.returns(Float) }
      # Monotonic seconds, immune to the wall clock moving under a long wait.
      MONOTONIC_CLOCK = T.let(-> { Process.clock_gettime(Process::CLOCK_MONOTONIC).to_f }, Clock)
      # The dev a child runs as: this one, as every plan verb spawns it.
      OWN_DEV = ChildDev::OWN_DEV
      # The run URL's scheme for a run on this machine: `local:<dispatch id>`.
      LOCAL_SCHEME = Run::LOCAL_SCHEME
      # The run a foreign lock stands for: another driver on this machine
      # holds the node.
      FOREIGN_RUN_URL = T.let("#{LOCAL_SCHEME}another driver on this machine".freeze, String)
      # What separates the ref from the line it prefixes, in a frame of several passes.
      PREFIX_SEPARATOR = " │ "
      # What separates a pass's ref from its title in the frame's title.
      TITLE_SEPARATOR = "  "
      # What separates two passes' labels in one frame's title.
      FRAME_SEPARATOR = " · "
      # How much of a child's log is read at once.
      READ_CHUNK = 65_536
      # The line end looked for in the byte buffer — as bytes, so the
      # search runs on a BINARY string.
      NEWLINE = T.let("\n".b, String)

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

        # @return [Integer, nil] the child's pid, once started
        sig { returns(T.nilable(Integer)) }
        attr_accessor :pid

        # @return [File, nil] this driver's reader on the child's log, from its start to its finish
        sig { returns(T.nilable(File)) }
        attr_accessor :output

        # @return [String] what the child wrote since its last newline
        sig { returns(String) }
        attr_reader :pending

        # @return [Process::Status, nil] how the child exited, once it has
        sig { returns(T.nilable(Process::Status)) }
        attr_accessor :exit_status

        # @return [Pathname, nil] the child's log — its stdout and stderr,
        #   the file itself — once started, under this record
        sig { returns(T.nilable(Pathname)) }
        attr_accessor :log_path

        # @return [Time] when the dispatch was accepted
        sig { returns(Time) }
        attr_reader :dispatched_at

        # @return [Time, nil] when the child ended, once it has
        sig { returns(T.nilable(Time)) }
        attr_accessor :ended_at

        # @param dispatch [Dispatch]
        # @param lock [File] the node's lock, held
        # @param dispatched_at [Time] now, by default
        sig { params(dispatch: Dispatch, lock: File, dispatched_at: Time).void }
        def initialize(dispatch:, lock:, dispatched_at: Time.now)
          @dispatch = dispatch
          @lock = lock
          @dispatched_at = dispatched_at
          @status = T.let(Run::Status::Queued, Run::Status)
          @outcome = T.let(nil, T.nilable(Run::Outcome))
          @worktree = T.let(nil, T.nilable(Pathname))
          @pid = T.let(nil, T.nilable(Integer))
          @output = T.let(nil, T.nilable(File))
          @pending = T.let((+"").b, String)
          @exit_status = T.let(nil, T.nilable(Process::Status))
          @log_path = T.let(nil, T.nilable(Pathname))
          @ended_at = T.let(nil, T.nilable(Time))
        end

        sig { returns(T::Boolean) }
        def in_flight?
          status != Run::Status::Completed
        end

        sig { returns(T::Boolean) }
        def running?
          status == Run::Status::InProgress
        end

        sig { returns(Run) }
        def run
          Run.new(
            status: status, outcome: outcome, url: "#{LOCAL_SCHEME}#{dispatch.id}", worktree: worktree, log: log_path,
            exit_status: exit_status&.exitstatus,
          )
        end

        # The job as its run record says it (dev#1179): the same facts
        # {#run} answers from memory, for the build dir.
        #
        # @return [BuildRecord::RunRecord]
        sig { returns(BuildRecord::RunRecord) }
        def run_record
          BuildRecord::RunRecord.new(
            ref: ref, dispatch_id: dispatch.id, status: status, outcome: outcome, exit_status: exit_status&.exitstatus, pid: pid,
            dispatched_at: dispatched_at, ended_at: ended_at, worktree: worktree, log: log_path,
          )
        end

        # @return [IssueRef] the node the job runs the pass of
        sig { returns(IssueRef) }
        def ref
          dispatch.node
        end

        # @return [String] the ref as a plan of the dispatch's owner writes it
        sig { returns(String) }
        def short_ref
          ref.relative_to(dispatch.plan.owner_repo)
        end

        # @return [String] `<ref>  <title>`, the ref alone when the dispatch carries no title
        sig { returns(String) }
        def label
          [short_ref, dispatch.title].compact.join(TITLE_SEPARATOR)
        end
      end

      # @param checkouts [Checkouts] where each repo's checkout is
      # @param ui [Dev::Ui] where the children's output is echoed, framed per pass
      # @param record [BuildRecord] the driver's build record, where each pass's log goes
      # @param jobs [Integer, nil] the cap on how many passes run at once; nil, the
      #   default, starts every queued one (dev#1153)
      # @param dev [Array<String>] the dev command a child runs as; this dev's own by default
      # @param locks [IssueLocks] the per-node locks; this machine's, under the state home, by default
      # @param poll_interval [Float] seconds between looks at the logs and at another driver's lock
      # @param children [ChildProcesses] how the passes' children are started, interrupted and reaped
      # @param sleeper [Proc] what waits the poll interval out; `Kernel.sleep` by default
      # @param clock [Proc] what tells the time a deadline is measured on; the monotonic clock by default
      sig do
        params(
          checkouts: Checkouts, ui: Dev::Ui, record: BuildRecord, jobs: T.nilable(Integer), dev: T::Array[String], locks: IssueLocks,
          poll_interval: Float, children: ChildProcesses, sleeper: Sleeper, clock: Clock,
        ).void
      end
      def initialize(checkouts:, ui:, record:, jobs: nil, dev: OWN_DEV, locks: IssueLocks.new(dir: IssueLocks.nodes_dir(env: ENV.to_h)),
        poll_interval: POLL_INTERVAL, children: ChildProcesses.new, sleeper: DEFAULT_SLEEPER, clock: MONOTONIC_CLOCK)
        super()
        @checkouts = checkouts
        @ui = ui
        @record = record
        @jobs = jobs
        @dev = dev
        @locks = locks
        @poll_interval = poll_interval
        @children = children
        @sleeper = sleeper
        @clock = clock
        @own = T.let({}, T::Hash[IssueRef, Job])
        @foreign = T.let({}, T::Hash[IssueRef, Pathname])
        # Every build dir on the machine, this record's siblings: where
        # another driver's run records are read from (dev#1179).
        @records = T.let(BuildRecords.new(root: record.dir.dirname), BuildRecords)
        # The abandoned records said already, by build id and ref: each is said once.
        @abandoned_said = T.let(Set.new, T::Set[[String, IssueRef]])
        # Whether the open frame holds several passes, so their lines need telling apart.
        @interleaved = T.let(false, T::Boolean)
      end

      # The node's run listed first (plans#139, *a dispatch is found by
      # name*): this driver's own pass from memory, else the machine's
      # run records — a pass in flight under another live driver's
      # record is the node's run, answered as that driver recorded it,
      # and nothing is started. Then the lock, the backstop for a pass
      # dispatched and not yet recorded: refused, the node is another
      # driver's run all the same.
      sig { override.params(dispatch: Dispatch).returns(Run) }
      def dispatch(dispatch)
        ref = dispatch.node
        own = @own[ref]
        return own.run if own&.in_flight?

        listed = recorded_runs([ref])[ref]
        if listed&.in_flight?
          @foreign[ref] = @locks.path(ref)
          return listed
        end

        lock = @locks.acquire(ref)
        if lock.nil?
          @foreign[ref] = @locks.path(ref)
          return foreign_run
        end

        job = Job.new(dispatch: dispatch, lock: lock)
        @own[ref] = job
        pump
        # A started job was recorded as it started; a queued one is recorded as such.
        @record.write_run(job.run_record) unless job.running?
        job.run
      end

      # This driver's own passes from memory; every other ref from the
      # newest run record any build dir on the machine holds for it,
      # else from a lock another driver holds.
      sig { override.params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def status(refs)
        recorded = recorded_runs(refs.reject { |ref| @own.key?(ref) })
        refs.to_h { |ref| [ref, run_of(ref, recorded)] }.compact
      end

      sig { override.params(owner_repo: String).returns(T::Boolean) }
      def runnable?(owner_repo)
        !@checkouts.locate(owner_repo).nil?
      end

      sig { override.returns(T::Boolean) }
      def in_flight?
        @own.values.any?(&:in_flight?) || !@foreign.empty?
      end

      # Until a pass of this driver ends, another driver's lock lets go,
      # the driver is woken, or the timeout runs out. The passes running
      # are attended inside one frame titled with each, their lines
      # echoed as they arrive. With a `woken` to ask, no look sleeps
      # past WAKE_SLICE, and the question is asked after each.
      sig { override.params(timeout: Integer, woken: T.nilable(Woken)).void }
      def wait(timeout:, woken: nil)
        return unless in_flight?

        deadline = monotonic_now + timeout
        running = @own.values.select(&:running?)
        if running.empty?
          idle(deadline, woken)
        else
          @ui.frame(running.map(&:label).join(FRAME_SEPARATOR)) { attend(running, deadline, woken) }
        end
      end

      # Each running child is interrupted and reaped — what it left in
      # its log echoed, its outcome the exit's
      # (a pass the signal ended is a failure), its lock let go — the
      # queued ones never start, their run records taken back, and a
      # foreign lock is forgotten: the driver that holds it goes on.
      sig { override.returns(T::Array[IssueRef]) }
      def stop
        running = @own.values.select(&:running?)
        running.each { |job| interrupt(job) }
        running.each do |job|
          reap(job)
          finish(job)
        end
        @own.values.select { |job| job.status == Run::Status::Queued }.each do |job|
          job.lock.close
          @record.remove_run(job.ref)
          @own.delete(job.ref)
        end
        @foreign.clear
        running.map(&:ref)
      end

      private

      # Ctrl-C to the child, as its terminal would send it. One already
      # dead (the operator's Ctrl-C reached the whole group before the
      # driver's stop did) still takes it: the child is this process's
      # until the reap, and a signal to an unreaped child is delivered.
      #
      # @param job [Job]
      # @return [void]
      sig { params(job: Job).void }
      def interrupt(job)
        return if job.exit_status

        @children.interrupt(T.must(job.pid))
      end

      # Block until the child exits, keeping how.
      #
      # @param job [Job]
      # @return [void]
      sig { params(job: Job).void }
      def reap(job)
        return if job.exit_status

        job.exit_status = @children.wait(T.must(job.pid))
      end

      # Start every queued job — or, under a cap, as many as the cap leaves room for.
      #
      # @return [void]
      sig { void }
      def pump
        queued = @own.values.select { |job| job.status == Run::Status::Queued }
        cap = @jobs
        startable = cap.nil? ? queued : queued.take([cap - @own.values.count(&:running?), 0].max)
        startable.each { |job| start(job) }
      end

      # Spawn the job's child with its log as both its streams — the
      # file itself, opened fresh, so the child's output outlives this
      # driver as the child does (dev#1222): a pass whose driver died
      # writes on, and a watcher reads the whole of it. This driver
      # follows the file from its start, echoing each line as it lands.
      # A pass's log is `<n>.log` under this record. The run record says
      # in progress, with the child's pid and the worktree the pass works
      # in, once it is.
      #
      # @param job [Job]
      # @return [void]
      # @raise [NoCheckoutError]
      sig { params(job: Job).void }
      def start(job)
        job.status = Run::Status::InProgress
        path = log_path_of(job.dispatch)
        FileUtils.mkdir_p(path.dirname)
        job.log_path = path
        job.worktree = worktree_of(job.dispatch)
        argv = argv_of(job.dispatch)
        # The lock's descriptor goes to the child as itself: the pass
        # holds its node as long as it runs, whatever becomes of this
        # driver (dev#1222). The pass keeps it from its own children
        # (`IssueLocks.keep_inherited`).
        env = environment_of(job.dispatch).merge(IssueLocks::FD_ENV => job.lock.fileno.to_s)
        File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o644) do |log|
          job.pid = @children.spawn(env: env, argv: argv, chdir: cwd_of(job.dispatch), out: log, lock: job.lock)
        end
        job.output = File.open(path, "rb")
        @record.write_run(job.run_record)
      end

      # @param dispatch [Dispatch]
      # @return [Pathname] where the child's output goes: `<n>.log` under this record
      sig { params(dispatch: Dispatch).returns(Pathname) }
      def log_path_of(dispatch)
        @record.log_path(dispatch.node.number)
      end

      # Nothing of this driver's runs: look at the foreign locks until one
      # lets go, the driver is woken, or the deadline passes.
      #
      # @param deadline [Float] the monotonic instant the wait gives up at
      # @param woken [Proc, nil] whether the driver was woken; nil when nothing can wake it
      # @return [void]
      sig { params(deadline: Float, woken: T.nilable(Woken)).void }
      def idle(deadline, woken)
        loop do
          remaining = deadline - monotonic_now
          return if remaining <= 0

          @sleeper.call(look_of(remaining, woken))
          return if release_foreign || woken&.call
        end
      end

      # Echo the passes' lines as they arrive until one of them exits —
      # then finish every one that did, start what was queued and return
      # — or a foreign lock lets go, the driver is woken, or the deadline
      # passes with every pass still running.
      #
      # @param running [Array<Job>] the passes in the frame
      # @param deadline [Float] the monotonic instant the wait gives up at
      # @param woken [Proc, nil] whether the driver was woken; nil when nothing can wake it
      # @return [void]
      sig { params(running: T::Array[Job], deadline: Float, woken: T.nilable(Woken)).void }
      def attend(running, deadline, woken)
        @interleaved = running.size > 1
        loop do
          relay(running, deadline, woken)
          finished = running.select { |job| exited?(job) }
          unless finished.empty?
            finished.each { |job| finish(job) }
            pump
            return
          end
          return if release_foreign || woken&.call || monotonic_now >= deadline
        end
      end

      # One look at the logs: each that has grown is read and its whole
      # lines echoed; with nothing new anywhere, the poll interval's
      # sleep, never past the deadline. A regular file has no readiness
      # to wait on, so the look is a poll.
      #
      # @param running [Array<Job>]
      # @param deadline [Float] the monotonic instant the wait gives up at
      # @param woken [Proc, nil] whether the driver was woken; nil when nothing can wake it
      # @return [void]
      sig { params(running: T::Array[Job], deadline: Float, woken: T.nilable(Woken)).void }
      def relay(running, deadline, woken)
        return if running.map { |job| read_some(job) }.any?

        look = [look_of(deadline - monotonic_now, woken), 0.0].max
        @sleeper.call(look) if look.positive?
      end

      # How long one look sleeps: the poll interval, cut to what is left
      # of the wait, and — with a `woken` to ask — to WAKE_SLICE, so the
      # question is asked within a second of the touch.
      #
      # @param remaining [Float] the seconds left to the deadline
      # @param woken [Proc, nil] whether the driver was woken; nil when nothing can wake it
      # @return [Float]
      sig { params(remaining: Float, woken: T.nilable(Woken)).returns(Float) }
      def look_of(remaining, woken)
        look = [@poll_interval, remaining].min
        woken ? [look, WAKE_SLICE.to_f].min : look
      end

      # @return [Float] the clock's seconds, the deadline's measure
      sig { returns(Float) }
      def monotonic_now
        @clock.call
      end

      # Read what the child has written to its log since the last read,
      # echo the whole lines of it, and keep the rest for the next read.
      # The pending buffer holds bytes: a read can end inside a
      # codepoint, and a line is decoded only once its newline has
      # arrived (`echo_lines`).
      #
      # @param job [Job]
      # @return [Boolean] whether anything was read (false with nothing new)
      sig { params(job: Job).returns(T::Boolean) }
      def read_some(job)
        output = job.output
        return false if output.nil?

        chunk = output.read(READ_CHUNK)
        return false if chunk.nil? || chunk.empty?

        job.pending << chunk
        echo_lines(job)
        true
      end

      # Cut every whole line off the byte buffer, by byte, and echo it
      # decoded; what follows the last newline — possibly half a
      # codepoint — waits for the next read.
      #
      # @param job [Job]
      # @return [void]
      sig { params(job: Job).void }
      def echo_lines(job)
        while (newline = job.pending.index(NEWLINE))
          echo(job, decode(T.must(job.pending.slice!(0..newline))).chomp)
        end
      end

      # The child's bytes as the UTF-8 they are. The file hands over
      # BINARY, and a BINARY line cannot join the UTF-8 prefix (`│`);
      # a byte sequence that is not UTF-8 — a child writing another
      # encoding, a codepoint cut by the child's own exit — is shown
      # with the replacement character rather than refused.
      #
      # @param bytes [String]
      # @return [String]
      sig { params(bytes: String).returns(String) }
      def decode(bytes)
        bytes.force_encoding(Encoding::UTF_8).scrub
      end

      # One line of the child's, as the terminal would have left it:
      # what follows the last carriage return (a progress bar redrawn in
      # place shows its last state; a `\r\n` ending shows nothing extra),
      # prefixed with the pass's ref when the frame holds several passes.
      #
      # @param job [Job]
      # @param line [String] without its newline
      # @return [void]
      sig { params(job: Job, line: String).void }
      def echo(job, line)
        shown = line.split("\r").last || ""
        @ui.echo(@interleaved ? "#{job.short_ref}#{PREFIX_SEPARATOR}#{shown}" : shown)
      end

      # Whether the child has exited, reaping it when it has.
      #
      # @param job [Job]
      # @return [Boolean]
      sig { params(job: Job).returns(T::Boolean) }
      def exited?(job)
        return true if job.exit_status

        status = @children.exit_status(T.must(job.pid))
        job.exit_status = status
        !status.nil?
      end

      # The child exited: echo what it left in its log — everything it
      # wrote; a grandchild it left writing adds to the file, not to
      # this frame — then the run's outcome, its kept worktree, the run
      # record written as ended, and the lock let go.
      #
      # @param job [Job]
      # @return [void]
      sig { params(job: Job).void }
      def finish(job)
        nil while read_some(job)
        echo(job, decode(job.pending.dup)) unless job.pending.empty?
        job.pending.clear
        job.output&.close
        job.output = nil
        job.status = Run::Status::Completed
        job.outcome = outcome_of(T.must(job.exit_status))
        job.worktree = kept_worktree(job.dispatch)
        job.ended_at = Time.now
        # Written before the lock lets go: a driver waiting on the lock reads the end, never a record still in flight.
        @record.write_run(job.run_record)
        job.lock.close
      end

      # @param dispatch [Dispatch]
      # @return [Array<String>] `dev plan build-node <plan> <node>
      #   [--rework] [--model M]` — the flag for a rework dispatch
      #   (dev#1334), the model the driver passes through
      sig { params(dispatch: Dispatch).returns(T::Array[String]) }
      def argv_of(dispatch)
        model = dispatch.model
        [
          *@dev, "plan", "build-node", dispatch.plan.to_s, dispatch.node.to_s,
          *(dispatch.rework ? ["--rework"] : []), *(model ? ["--model", model] : []),
        ]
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
      # @return [Pathname] the node repo's checkout
      # @raise [NoCheckoutError]
      sig { params(dispatch: Dispatch).returns(Pathname) }
      def cwd_of(dispatch)
        node = dispatch.node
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
      # PR or a closure, so one still there is a failed pass's.
      #
      # @param dispatch [Dispatch]
      # @return [Pathname, nil]
      sig { params(dispatch: Dispatch).returns(T.nilable(Pathname)) }
      def kept_worktree(dispatch)
        path = worktree_of(dispatch)
        path.directory? ? path : nil
      end

      # Where a node's pass works: the node's worktree under its checkout's
      # common dir, named before the pass makes it so the record says where
      # to look while the pass runs (dev#1234).
      #
      # @param dispatch [Dispatch]
      # @return [Pathname]
      # @raise [NoCheckoutError]
      sig { params(dispatch: Dispatch).returns(Pathname) }
      def worktree_of(dispatch)
        node = dispatch.node
        checkout = @checkouts.checkout(node.owner_repo) ||
          raise(NoCheckoutError, "#{node.owner_repo} has no checkout on this machine — `dev clone #{node.owner_repo}` first")
        checkout.worktree_path(node.number)
      end

      # The machine's listing of local runs (dev#1179): each ref's newest
      # run record across every build dir here, an abandoned one said
      # once and passed over.
      #
      # @param refs [Array<IssueRef>]
      # @return [Hash{IssueRef => Run}]
      sig { params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def recorded_runs(refs)
        @records.latest_runs(refs) { |ref, record| say_abandoned(ref, record) }
      end

      # @param ref [IssueRef]
      # @param recorded [Hash{IssueRef => Run}] the machine's run records, read for this look
      # @return [Run, nil] the own job's run, the newest record's, a foreign lock's, or nothing
      sig { params(ref: IssueRef, recorded: T::Hash[IssueRef, Run]).returns(T.nilable(Run)) }
      def run_of(ref, recorded)
        own = @own[ref]
        return own.run if own

        recorded[ref] || (foreign_run if @foreign.key?(ref) || foreign_held?(ref))
      end

      # A record in flight whose driver is gone, said once. While the
      # pass itself still holds the node's lock it outlived its driver
      # (dev#1222): the node reads as running off the lock, and the
      # operator is told the pass goes on. Lock free, the record is
      # abandoned: the node reads as if never run, and the operator
      # knows which build dir left the record.
      #
      # @param ref [IssueRef]
      # @param record [BuildRecord] the build whose driver left it
      # @return [void]
      sig { params(ref: IssueRef, record: BuildRecord).void }
      def say_abandoned(ref, record)
        return unless @abandoned_said.add?([record.id, ref])

        from = @record.driver.ref.owner_repo
        @ui.note(foreign_held?(ref) ? record.orphaned_notice(ref, from: from) : record.abandoned_notice(ref, from: from))
      end

      sig { returns(Run) }
      def foreign_run
        Run.new(status: Run::Status::InProgress, outcome: nil, url: FOREIGN_RUN_URL)
      end

      # Whether another process holds the node's lock, remembering it when so.
      #
      # @param ref [IssueRef]
      # @return [Boolean]
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def foreign_held?(ref)
        path = @locks.path(ref)
        return false unless path.exist?

        lock = @locks.acquire(ref)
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
    end
  end
end

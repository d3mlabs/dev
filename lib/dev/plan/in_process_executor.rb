# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "set"
require_relative "../lifecycle/git"
require_relative "../ui"
require_relative "build_record"
require_relative "build_records"
require_relative "checkouts"
require_relative "child_dev"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "executor"
require_relative "issue_ref"
require_relative "node_checkout"
require_relative "run"
require_relative "state_home"

module Dev
  module Plan
    # The `Plan::Executor` that runs on this machine (plans#104's phase 2,
    # the `--local` driver): `dispatch` runs `dev plan build-node` in a
    # subprocess per node — this dev's own `bin/dev`, in the node repo's
    # checkout, the dispatch inputs on its environment under the stub's
    # `DEV_PLAN_*` names, so the pass reads them as it would in a job — or
    # `dev plan build-driver` for a sub-plan's driver — every queued job started
    # as it is dispatched, so the frontier runs at once as it does under
    # the dispatching executor, unless a `jobs` cap queues the rest
    # (dev#1153) — each node's pass in a worktree of its own, so two
    # nodes of one repo run side by side (dev#1143); `status`
    # is that subprocess; the lock is a flock per node under the state
    # dir, so two drivers on one machine converge on a node instead of
    # running it twice: the second finds the lock held and reads the node
    # as running. A completed run keeps its outcome for this process's
    # life (a failed node is not retried by this driver; a restarted one
    # re-derives) and, for a node's pass that failed, the worktree it
    # kept — read back from the checkout, for the tally to name.
    #
    # The child never inherits the terminal (dev#1152): its stdout and
    # stderr are one pipe the driver drains on `wait`, each line echoed
    # through the driver's Ui inside a frame opened for the passes running
    # — titled `<ref>  <title>`, so the pass's `dev up`, its agent stream
    # and its notes all render nested under the driver's frame, none at
    # column 0 — and, in a frame holding several passes, prefixed
    # `<ref> │ ` so a reader can tell two interleaved passes apart; a
    # frame of one pass has no prefix, its title names the pass. A frame
    # holds the passes running when `wait` opened it and closes when one
    # of them ends — or when the driver's tick runs out (dev#1178), the
    # passes still running, so the driver re-derives what GitHub shows by
    # hand; the next `wait` opens the next frame and the relay goes on. A
    # child that never closes its pipe (a grandchild holding it) is
    # drained until its process exits; the outcome path is the exit
    # status as before.
    #
    # Everything the pipe delivers is also written, as delivered, to the
    # pass's log under the driver's build record (dev#1155) — what the
    # board's log view follows and the tally names beside a kept
    # worktree — and a sub-plan's driver is started with the records'
    # root on its environment, so its own record lands beside this one.
    #
    # Each pass also leaves a run record beside its log (dev#1179): a
    # `<node number>.json` written at dispatch, when the child starts
    # and when it ends, so the pass's status and outcome are a fact of
    # the build dir and not of this process's memory. `status` answers
    # from memory for the passes this driver dispatched and, for every
    # other ref, from the newest run record of any build dir on the
    # machine — a sub-plan driver's failed pass reads `failed` in its
    # parent's derivation, in a fresh board's, and in a restarted
    # driver's; a record left in flight by a driver that died reads as
    # abandoned — no run, said once naming the build dir — so the node
    # derives `ready` again.
    class InProcessExecutor < Executor
      extend T::Sig

      # The node repo has no checkout on this machine: `runnable?` said
      # so, and the driver should not have dispatched it.
      class NoCheckoutError < RuntimeError; end

      # How often a driver waiting on another driver's lock looks again,
      # and the longest a pass's line waits in the pipe before it is shown.
      POLL_INTERVAL = 2.0
      # The dev a child runs as: this one, as every plan verb spawns it.
      OWN_DEV = ChildDev::OWN_DEV
      # The run URL's scheme for a run on this machine: `local:<dispatch id>`.
      LOCAL_SCHEME = Run::LOCAL_SCHEME
      # The run a foreign lock stands for: another driver on this machine
      # holds the node.
      FOREIGN_RUN_URL = T.let("#{LOCAL_SCHEME}another driver on this machine".freeze, String)
      # Where the per-node locks live under the state home (`StateHome`).
      LOCKS_DIR_NAME = "plan-locks"
      # What separates the ref from the line it prefixes, in a frame of several passes.
      PREFIX_SEPARATOR = " │ "
      # What separates a pass's ref from its title in the frame's title.
      TITLE_SEPARATOR = "  "
      # What separates two passes' labels in one frame's title.
      FRAME_SEPARATOR = " · "
      # How much of a child's pipe is read at once.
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

        # @return [IO, nil] the read end of the child's output, until it closes
        sig { returns(T.nilable(IO)) }
        attr_accessor :output

        # @return [String] what the child wrote since its last newline
        sig { returns(String) }
        attr_reader :pending

        # @return [Process::Status, nil] how the child exited, once it has
        sig { returns(T.nilable(Process::Status)) }
        attr_accessor :exit_status

        # @return [File, nil] the pass's log, written while the child runs
        #   and closed with it; a driver's job has none
        sig { returns(T.nilable(File)) }
        attr_accessor :log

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
          @output = T.let(nil, T.nilable(IO))
          @pending = T.let((+"").b, String)
          @exit_status = T.let(nil, T.nilable(Process::Status))
          @log = T.let(nil, T.nilable(File))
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
          Run.new(status: status, outcome: outcome, url: "#{LOCAL_SCHEME}#{dispatch.id}", worktree: worktree, log: log_path)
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

        # @return [Pathname, nil] the pass's log; a driver's job has none
        sig { returns(T.nilable(Pathname)) }
        def log_path
          log && Pathname(T.must(log).path)
        end

        # @return [IssueRef] what the job runs: the node, or the plan for a driver
        sig { returns(IssueRef) }
        def ref
          dispatch.node || dispatch.plan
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
      # @param locks_dir [Pathname] where the per-node locks live
      # @param poll_interval [Float] seconds between looks at the pipes and at another driver's lock
      sig do
        params(
          checkouts: Checkouts, ui: Dev::Ui, record: BuildRecord, jobs: T.nilable(Integer), dev: T::Array[String], locks_dir: Pathname,
          poll_interval: Float,
        ).void
      end
      def initialize(checkouts:, ui:, record:, jobs: nil, dev: OWN_DEV, locks_dir: self.class.default_locks_dir,
        poll_interval: POLL_INTERVAL)
        super()
        @checkouts = checkouts
        @ui = ui
        @record = record
        @jobs = jobs
        @dev = dev
        @locks_dir = locks_dir
        @poll_interval = poll_interval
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

      class << self
        extend T::Sig

        # @param env [Hash{String => String, nil}]
        # @return [Pathname] `$XDG_STATE_HOME/dev/plan-locks`
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def default_locks_dir(env: ENV.to_h)
          StateHome.dir(env:) / LOCKS_DIR_NAME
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
        # A started job was recorded as it started; a queued one is recorded as such.
        @record.write_run(job.run_record) unless job.running?
        job.run
      end

      # This driver's own passes from memory; every other ref from the
      # newest run record any build dir on the machine holds for it,
      # else from a lock another driver holds.
      sig { override.params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def status(refs)
        recorded = @records.latest_runs(refs.reject { |ref| @own.key?(ref) }) { |ref, record| say_abandoned(ref, record) }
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
      # or the timeout runs out. The passes running are attended inside
      # one frame titled with each, their lines echoed as they arrive.
      sig { override.params(timeout: Integer).void }
      def wait(timeout:)
        return unless in_flight?

        deadline = monotonic_now + timeout
        running = @own.values.select(&:running?)
        if running.empty?
          idle(deadline)
        else
          @ui.frame(running.map(&:label).join(FRAME_SEPARATOR)) { attend(running, deadline) }
        end
      end

      # Each running child is interrupted and reaped — what it left in
      # the pipe drained into its log and echoed, its outcome the exit's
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

        Process.kill("INT", T.must(job.pid))
      end

      # Block until the child exits, keeping how.
      #
      # @param job [Job]
      # @return [void]
      sig { params(job: Job).void }
      def reap(job)
        return if job.exit_status

        _pid, status = Process.wait2(T.must(job.pid))
        job.exit_status = status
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

      # Spawn the job's child with one pipe for both its streams; the
      # write end is the child's alone once spawned, so the read end sees
      # EOF when the child (and whatever it left holding it) is gone. A
      # node's pass gets its log opened first, unbuffered, so a reader
      # following it sees each chunk as the pipe delivered it; the run
      # record says in progress, with the child's pid, once it is.
      #
      # @param job [Job]
      # @return [void]
      # @raise [NoCheckoutError]
      sig { params(job: Job).void }
      def start(job)
        job.status = Run::Status::InProgress
        node = job.dispatch.node
        job.log = File.open(@record.log_path(node.number), File::WRONLY | File::CREAT | File::TRUNC, 0o644).tap { |log| log.sync = true } if node
        argv = argv_of(job.dispatch)
        reader, writer = IO.pipe
        options = { chdir: cwd_of(job.dispatch).to_s, [:out, :err] => writer }
        job.pid = T.unsafe(Process).spawn(environment_of(job.dispatch), *argv, **options)
        writer.close
        job.output = reader
        @record.write_run(job.run_record)
      end

      # Nothing of this driver's runs: look at the foreign locks until one
      # lets go or the deadline passes.
      #
      # @param deadline [Float] the monotonic instant the wait gives up at
      # @return [void]
      sig { params(deadline: Float).void }
      def idle(deadline)
        loop do
          remaining = deadline - monotonic_now
          return if remaining <= 0

          sleep([@poll_interval, remaining].min)
          return if release_foreign
        end
      end

      # Echo the passes' lines as they arrive until one of them exits —
      # then finish every one that did, start what was queued and return
      # — or a foreign lock lets go, or the deadline passes with every
      # pass still running.
      #
      # @param running [Array<Job>] the passes in the frame
      # @param deadline [Float] the monotonic instant the wait gives up at
      # @return [void]
      sig { params(running: T::Array[Job], deadline: Float).void }
      def attend(running, deadline)
        @interleaved = running.size > 1
        loop do
          relay(running, deadline)
          finished = running.select { |job| exited?(job) }
          unless finished.empty?
            finished.each { |job| finish(job) }
            pump
            return
          end
          return if release_foreign || monotonic_now >= deadline
        end
      end

      # One look at the pipes still open, for at most the poll interval
      # and never past the deadline: each that has something is read and
      # its whole lines echoed. With every pipe closed the look is the
      # interval's sleep, so a child that closed its output early is
      # still polled for its exit.
      #
      # @param running [Array<Job>]
      # @param deadline [Float] the monotonic instant the wait gives up at
      # @return [void]
      sig { params(running: T::Array[Job], deadline: Float).void }
      def relay(running, deadline)
        # Keyed before any read: a read that meets EOF drops the job's pipe.
        by_pipe = running.filter_map { |job| [T.must(job.output), job] if job.output }.to_h
        look = [[@poll_interval, deadline - monotonic_now].min, 0.0].max
        readable, = IO.select(by_pipe.keys, nil, nil, look)
        (readable || []).each { |io| read_some(by_pipe.fetch(io)) }
      end

      # @return [Float] monotonic seconds, immune to the wall clock moving under a long wait
      sig { returns(Float) }
      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC).to_f
      end

      # Read what the child has written, write it to the pass's log as it
      # came, echo the whole lines of it, and keep the rest for the next
      # read. EOF closes the pipe's read end. The pending buffer holds
      # bytes: a read can end inside a codepoint, and a line is decoded
      # only once its newline has arrived (`echo_lines`).
      #
      # @param job [Job]
      # @return [Boolean] whether anything was read (false at EOF or with nothing ready)
      sig { params(job: Job).returns(T::Boolean) }
      def read_some(job)
        output = job.output
        return false if output.nil?

        begin
          chunk = output.read_nonblock(READ_CHUNK)
        rescue IO::WaitReadable
          return false
        rescue EOFError
          output.close
          job.output = nil
          return false
        end
        job.log&.write(chunk)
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

      # The child's bytes as the UTF-8 they are. The pipe hands over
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

        _pid, status = Process.wait2(T.must(job.pid), Process::WNOHANG)
        job.exit_status = status
        !status.nil?
      end

      # The child exited: echo what it left in the pipe — to its EOF, or
      # to what is there now when a grandchild still holds the write end
      # — then the log closed, the run's outcome, its kept worktree, the
      # run record written as ended, and the lock let go.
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
        job.log&.close
        job.status = Run::Status::Completed
        job.outcome = outcome_of(T.must(job.exit_status))
        job.worktree = kept_worktree(job.dispatch)
        job.ended_at = Time.now
        # Written before the lock lets go: a driver waiting on the lock reads the end, never a record still in flight.
        @record.write_run(job.run_record)
        job.lock.close
      end

      # @param dispatch [Dispatch]
      # @return [Array<String>] `dev plan build-node <plan> <node>`, or
      #   `dev plan build-driver <plan> --record <id> [--jobs N]` for a
      #   driver — the one way a local driver starts (dev#1161), its
      #   record under the id it is dispatched by, the cap carried only
      #   when one is in effect, so a sub-plan's driver inherits it as it
      #   inherits the model, and no selection flag: a sub-plan's driver
      #   builds its subtree; the selection was the operator's, once, at
      #   the root (dev#1163)
      sig { params(dispatch: Dispatch).returns(T::Array[String]) }
      def argv_of(dispatch)
        node = dispatch.node
        model = dispatch.model
        cap = @jobs
        verb = if node
          ["build-node", dispatch.plan.to_s, node.to_s]
        else
          ["build-driver", dispatch.plan.to_s, "--record", dispatch.id, *(cap ? ["--jobs", cap.to_s] : [])]
        end
        [*@dev, "plan", *verb, *(model ? ["--model", model] : [])]
      end

      # The dispatch inputs under the stub's `DEV_PLAN_*` names, the
      # harness's shadowenv record removed, and the build records' root
      # — this record's parent — so a sub-plan's driver writes its record
      # beside this one, where the board looks it up by the dispatch id.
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
        env[BuildRecords::DIR_ENV] = @record.dir.dirname.to_s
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
      # @param recorded [Hash{IssueRef => Run}] the machine's run records, read for this look
      # @return [Run, nil] the own job's run, the newest record's, a foreign lock's, or nothing
      sig { params(ref: IssueRef, recorded: T::Hash[IssueRef, Run]).returns(T.nilable(Run)) }
      def run_of(ref, recorded)
        own = @own[ref]
        return own.run if own

        recorded[ref] || (foreign_run if @foreign.key?(ref) || foreign_held?(ref))
      end

      # An abandoned record, said once: the node reads as if never run,
      # and the operator knows which build dir left the record.
      #
      # @param ref [IssueRef]
      # @param record [BuildRecord] the build whose driver left it
      # @return [void]
      sig { params(ref: IssueRef, record: BuildRecord).void }
      def say_abandoned(ref, record)
        return unless @abandoned_said.add?([record.id, ref])

        @ui.note(record.abandoned_notice(ref, from: @record.driver.ref.owner_repo))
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

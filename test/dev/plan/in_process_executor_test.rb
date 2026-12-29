# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/fake_children"
require "support/recording_ui"

# The in-process executor against real lock files and, behind the
# `Children` role, scripted children that write to their log in this
# process (dev#1271): what the executor decides — the command line, the
# environment, the relay of each line, the cap, the records — reads off
# the fake. What is a process fact stays a process: a grandchild on the
# pipe, a stop's interrupt, a pass outliving its dead driver, each
# against a fake `dev` script that records how it was run, says one
# line on stdout and one on stderr, and holds while a `hold` file exists.
transform!(RSpock::AST::Transformation)
class Dev::Plan::InProcessExecutorTest < Minitest::Test
  Run = Dev::Plan::Run
  REPO = "d3mlabs/demo"
  OTHER = "d3mlabs/other"
  # How often a process-backed executor looks at its children's logs.
  POLL = 0.05
  # How often a fake-backed executor looks: each look advances the fake
  # clock by this much and every child by one step of its script.
  FAKE_POLL = 0.01
  # A tick no pass here outlasts: what the wait is bounded by when the
  # test is about the pass, not the tick.
  TICK = 60

  # The executor's clock and sleeper as one: the sleeper advances the
  # clock by what it was asked, and nothing holds still for real.
  class FakeClock
    attr_reader :now

    def initialize
      @now = 0.0
    end

    def sleep(seconds)
      @now += seconds
    end

    def sleeper
      method(:sleep).to_proc
    end

    def clock
      -> { @now }
    end
  end

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  def dispatch(node: "demo#7", plan: "demo#1", bases: [], model: nil, title: nil)
    Dev::Plan::Dispatch.new(
      plan: ref(plan), node: node && ref(node), bases: bases, requester: "operator", id: Dev::Plan::Dispatch.mint_id,
      model: model, runner: "local", title: title,
    )
  end

  # A checkout for REPO (the driver's own) and one for OTHER under the
  # `dev clone` layout, each the least a repository is — a `.git` with
  # a HEAD, objects and refs — which is all git needs to answer their
  # common dir.
  def checkouts_under(dir)
    project = Pathname(dir) / "repo"
    search_root = Pathname(dir) / "src"
    other = search_root / "github.com" / "d3mlabs" / "other"
    [project, other].each do |checkout|
      FileUtils.mkdir_p(checkout / ".git" / "objects")
      FileUtils.mkdir_p(checkout / ".git" / "refs")
      (checkout / ".git" / "HEAD").write("ref: refs/heads/main\n")
    end
    Dev::Plan::Checkouts.new(project_root: project, origin_repo: REPO, search_root: search_root)
  end

  # An executor over the checkouts, a locks dir and the driver's record
  # under `dir`, its children the fake's and its time the clock's.
  # Returns [executor, children]. `jobs:` is the cap; none by default,
  # as the verb's default is (dev#1153).
  def build_env(dir, jobs: nil, ui: RecordingUi.new, children: FakeChildren.new, clock: FakeClock.new, id: BUILD_ID)
    executor = Dev::Plan::InProcessExecutor.new(
      checkouts: checkouts_under(dir), ui: ui, jobs: jobs, dev: ["dev"], locks: Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "locks"),
      poll_interval: FAKE_POLL, record: build_record(dir, id: id), children: children, sleeper: clock.sleeper, clock: clock.clock,
    )
    [executor, children]
  end

  # Children that say their pass begins, hold until released, say it ends and succeed.
  def holding_children
    FakeChildren.new { |start| FakeChildren.pass_of(start.ref, hold: true) }
  end

  # An executor whose children are processes: a fake `dev` script under
  # `dir`, run as this process's child. Returns [executor, fake] where
  # `fake` is where the script records. The script runs `script:`
  # instead of its own body when given. An interrupt ends the script as
  # it ends a pass (`dev plan build-node` is a Ruby, which dies on one):
  # the trap, because a shell waiting on a foreground child defers the
  # signal to the child's end and then carries on unless told.
  def build_process_env(dir, jobs: nil, ui: RecordingUi.new, script: nil, id: BUILD_ID)
    fake = Pathname(dir) / "fake"
    FileUtils.mkdir_p(fake)
    dev = fake / "dev"
    dev.write(script || <<~SH)
      #!/bin/sh
      trap 'exit 130' INT
      printf '%s\\n' "$*" > "#{fake}/argv.$DEV_PLAN_DISPATCH_ID"
      env | grep -e '^DEV_PLAN_' -e '^__shadowenv_data' | sort > "#{fake}/env.$DEV_PLAN_DISPATCH_ID"
      echo "pass of ${DEV_PLAN_NODE:-$DEV_PLAN_PLAN} begins"
      while [ -f "#{fake}/hold" ]; do sleep 0.02; done
      echo "pass of ${DEV_PLAN_NODE:-$DEV_PLAN_PLAN} ends" >&2
      exit 0
    SH
    dev.chmod(0o755)
    executor = Dev::Plan::InProcessExecutor.new(
      checkouts: checkouts_under(dir), ui: ui, jobs: jobs, dev: [dev.to_s], locks: Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "locks"),
      poll_interval: POLL, record: build_record(dir, id: id),
    )
    [executor, fake]
  end

  # The id of the driver's own build record, unless a test stands up a second driver.
  BUILD_ID = "20261223T100000Z-ab12"

  # The driver's record under `dir`, where the executor writes each pass's log.
  def build_record(dir, id: BUILD_ID)
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.now, checkout: Pathname(dir) / "repo",
    )
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds").create(id: id, driver: facts)
  end

  def echoes(ui)
    ui.rows.select { |kind, _text, _depth| kind == :echo }
  end

  # The frames the executor opened, in order, each as [title, the lines echoed inside it].
  def frames(ui)
    ui.rows.each_with_object([]) do |(kind, text, _depth), opened|
      case kind
      when :frame then opened << [text, []]
      when :echo then opened.last.fetch(1) << text
      end
    end
  end

  def recorded(fake, kind, dispatch)
    (fake / "#{kind}.#{dispatch.id}").read
  end

  # Whether the dispatch's child process started — its argv recorded —
  # within the bound: a started child writes it at once, a queued one
  # never, so the bound is met only by the latter.
  def started?(fake, dispatch, within: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    loop do
      return true if (fake / "argv.#{dispatch.id}").exist?
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep(POLL)
    end
  end

  test "dispatch runs the node's pass in its repo's checkout, the dispatch and the records' root on the environment, the harness's shadowenv record removed, the node's lock handed over as its descriptor" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir)
    dispatched = dispatch(node: "other#7", bases: ["ai/5-base"])
    log = Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log"
    worktree = Pathname(dir) / "src" / "github.com" / "d3mlabs" / "other" / ".git" / "dev" / "worktrees" / "7"

    When
    run = executor.dispatch(dispatched)
    executor.wait(timeout: TICK)
    started = children.start_of(dispatched)

    Then "the run is local, named by the dispatch id, its log under the driver's record, its worktree the node's, and ends in success"
    run == Run.new(status: Run::Status::InProgress, outcome: nil, url: "local:#{dispatched.id}", worktree: worktree, log: log)
    executor.status([dispatched.node]) ==
      { dispatched.node => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Success, url: "local:#{dispatched.id}", log: log, exit_status: 0) }
    !executor.in_flight?
    started.argv == ["dev", "plan", "build-node", "d3mlabs/demo#1", "d3mlabs/other#7"]
    started.chdir == Pathname(dir) / "src" / "github.com" / "d3mlabs" / "other"
    started.log_path == log
    started.lock_path == Pathname(dir) / "locks" / "d3mlabs--other--7.lock"
    started.env == {
      "__shadowenv_data" => nil,
      "DEV_PLAN_BASES" => "ai/5-base",
      "DEV_PLAN_BUILDS_DIR" => (Pathname(dir) / "builds").to_s,
      "DEV_PLAN_DISPATCH_ID" => dispatched.id,
      "DEV_PLAN_DRIVER_RUN" => "",
      "DEV_PLAN_LOCK_FD" => started.lock_fileno.to_s,
      "DEV_PLAN_MODEL" => "",
      "DEV_PLAN_NODE" => "d3mlabs/other#7",
      "DEV_PLAN_PLAN" => "d3mlabs/demo#1",
      "DEV_PLAN_REQUESTER" => "operator",
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pass's output — stdout and stderr both — is echoed through the driver's Ui inside a frame titled with the node's ref and title, every line one level under it, no prefix in a frame of one pass (dev#1152), and written as delivered to the pass's log under the record (dev#1155)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _children = build_env(dir, ui: ui)
    dispatched = dispatch(node: "other#7", title: "Executor port")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then "one nested frame at the caller's depth; both lines inside it, as written, the margin on every one; the log holds the same bytes"
    ui.rows == [
      [:frame, "other#7  Executor port", 0],
      [:echo, "pass of d3mlabs/other#7 begins", 1],
      [:echo, "pass of d3mlabs/other#7 ends", 1],
    ]
    ui.out_text == "other#7  Executor port\npass of d3mlabs/other#7 begins\npass of d3mlabs/other#7 ends\n"
    (Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log").read == "pass of d3mlabs/other#7 begins\npass of d3mlabs/other#7 ends\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver writes its output to its own record's driver.log, under the id it is dispatched by — no log under the parent's record — and its run record there names it (dev#1222)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _children = build_env(dir)
    dispatched = dispatch(node: nil, plan: "demo#4")
    driver_log = Pathname(dir) / "builds" / dispatched.id / "driver.log"

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    executor.status([dispatched.plan]).fetch(dispatched.plan).log == driver_log
    (Pathname(dir) / "builds" / "20261223T100000Z-ab12").children.map { |path| path.basename.to_s }.sort == ["4.json", "driver.json", "stream.ndjson"]
    recorded_run(dir, 4).fetch("log") == driver_log.to_s
    recorded_run(dir, 4).fetch("outcome") == "success"
    driver_log.read == "pass of d3mlabs/demo#4 begins\npass of d3mlabs/demo#4 ends\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pass writes its run record beside its log at dispatch — in progress, the child's pid, when — and again at its end: completed, its outcome, exit status, when it ended, the kept worktree (dev#1179)" do
    Given "a child that holds, then fails keeping its worktree"
    dir = Dir.mktmpdir("dev-plan-exec-")
    worktree = Pathname(dir) / "src" / "github.com" / "d3mlabs" / "other" / ".git" / "dev" / "worktrees" / "7"
    children = FakeChildren.new { |start| ["pass of #{start.ref} begins\n", :hold, -> { FileUtils.mkdir_p(worktree) }, 1] }
    executor, _children = build_env(dir, children: children)
    dispatched = dispatch(node: "other#7")
    before = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")

    When "dispatched; the record read while it runs; then the hold lifts and it ends"
    executor.dispatch(dispatched)
    in_flight = recorded_run(dir, 7)
    children.release
    executor.wait(timeout: TICK)
    ended = recorded_run(dir, 7)

    Then "in flight: the schema, the ref, the dispatch id, in progress, a live pid, dispatched at or after the test began, nothing ended, the worktree " \
         "the pass works in; ended: completed, the failure, the exit status, when, the worktree the pass kept — what the run in memory says, read back as a Run"
    in_flight.fetch("schema") == "dev-plan-run/1"
    in_flight.fetch("ref") == "d3mlabs/other#7"
    in_flight.fetch("dispatch_id") == dispatched.id
    in_flight.fetch("status") == "in_progress"
    in_flight.fetch("outcome").nil?
    in_flight.fetch("exit_status").nil?
    in_flight.fetch("pid") == Process.pid
    in_flight.fetch("dispatched_at") >= before
    in_flight.fetch("ended_at").nil?
    in_flight.fetch("worktree") == worktree.to_s
    in_flight.fetch("log") == (Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log").to_s
    ended.fetch("status") == "completed"
    ended.fetch("outcome") == "failure"
    ended.fetch("exit_status") == 1
    ended.fetch("pid") == in_flight.fetch("pid")
    ended.fetch("dispatched_at") == in_flight.fetch("dispatched_at")
    ended.fetch("ended_at") >= ended.fetch("dispatched_at")
    ended.fetch("worktree") == worktree.to_s
    build_record_at(dir).runs.map(&:run) == [executor.status([dispatched.node]).fetch(dispatched.node)]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "under a cap a queued pass's run record says queued with no pid, then in progress as it starts" do
    Given "a cap of one, two passes, the first holding"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir, jobs: 1, children: holding_children)
    first = dispatch(node: "demo#7")
    second = dispatch(node: "demo#8")

    When
    executor.dispatch(first)
    executor.dispatch(second)
    queued = recorded_run(dir, 8)
    children.release
    executor.wait(timeout: TICK)
    started = recorded_run(dir, 8)
    executor.wait(timeout: TICK) until !executor.in_flight?

    Then
    [queued.fetch("status"), queued.fetch("pid"), queued.fetch("dispatch_id")] == ["queued", nil, second.id]
    started.fetch("status") == "in_progress"
    started.fetch("pid") == Process.pid
    recorded_run(dir, 8).fetch("outcome") == "success"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "status answers a ref this driver never dispatched from the newest run record of another build dir on the machine: a failed pass there is this driver's `failed` (dev#1179)" do
    Given "a second build dir — another driver's, finished — holding a failed pass of demo#9 and, older, a succeeded one"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _children = build_env(dir)
    other = other_driver_record(dir, id: "20261223T090000Z-cd34", pid: Process.pid)
    older = other_driver_record(dir, id: "20261223T080000Z-ef56", pid: Process.pid)
    other.write_run(run_record(ref("demo#9"), dispatch_id: "20261223T090100Z-1111", outcome: Run::Outcome::Failure, at: Time.utc(2026, 12, 23, 9, 1), dir: other.dir))
    older.write_run(run_record(ref("demo#9"), dispatch_id: "20261223T080100Z-2222", outcome: Run::Outcome::Success, at: Time.utc(2026, 12, 23, 8, 1), dir: older.dir))

    When
    status = executor.status([ref("demo#9"), ref("demo#10")])

    Then "the newest dispatched answers, the run as the other driver recorded it; a ref with no record has none"
    status == {
      ref("demo#9") => Run.new(
        status: Run::Status::Completed, outcome: Run::Outcome::Failure, url: "local:20261223T090100Z-1111",
        worktree: Pathname("/src/demo/.git/dev/worktrees/9"), log: other.dir / "9.log", exit_status: 1,
      ),
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a run record still in flight whose driver is gone is abandoned: no run — the node derives ready — and a notice names the build dir, once" do
    Given "a build dir of a pid nothing has, its pass of demo#9 in progress; an older build's failed pass of it"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _children = build_env(dir, ui: ui)
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    dead = other_driver_record(dir, id: "20261223T090000Z-cd34", pid: dead_pid)
    dead.write_run(run_record(ref("demo#9"), dispatch_id: "20261223T090100Z-1111", outcome: nil, at: Time.utc(2026, 12, 23, 9, 1), dir: dead.dir))
    dead.write_run(run_record(ref("demo#11"), dispatch_id: "20261223T090100Z-3333", outcome: Run::Outcome::Failure, at: Time.utc(2026, 12, 23, 9, 1), dir: dead.dir))
    older = other_driver_record(dir, id: "20261223T080000Z-ef56", pid: Process.pid)
    older.write_run(run_record(ref("demo#9"), dispatch_id: "20261223T080100Z-2222", outcome: Run::Outcome::Failure, at: Time.utc(2026, 12, 23, 8, 1), dir: older.dir))

    When
    first = executor.status([ref("demo#9"), ref("demo#11")])
    again = executor.status([ref("demo#9")])

    Then "the abandoned record answers nothing and the older one stands in; a pass the dead driver did end still reads; the notice is said once"
    first.fetch(ref("demo#9")).url == "local:20261223T080100Z-2222"
    first.fetch(ref("demo#11")).outcome == Run::Outcome::Failure
    again == first.slice(ref("demo#9"))
    ui.rows == [
      [
        :note,
        "{{!}} demo#9: its pass under #{dead.dir} was abandoned — the driver of build 20261223T090000Z-cd34 (pid #{dead_pid}) " \
          "is gone before it ended; no run read from it",
        0,
      ],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "this driver's own pass answers from memory over any record, and its own run records are not read back as another driver's" do
    Given "a pass of demo#7 here, and another build's newer record saying demo#7 failed"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _children = build_env(dir)
    other = other_driver_record(dir, id: "20271223T090000Z-cd34", pid: Process.pid)
    other.write_run(run_record(ref("demo#7"), dispatch_id: "20271223T090100Z-1111", outcome: Run::Outcome::Failure, at: Time.utc(2027, 12, 23, 9, 1), dir: other.dir))
    dispatched = dispatch(node: "demo#7")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    executor.status([dispatched.node]).fetch(dispatched.node) ==
      Run.new(
        status: Run::Status::Completed, outcome: Run::Outcome::Success, url: "local:#{dispatched.id}",
        log: Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log", exit_status: 0,
      )

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The run record of `<n>.json` under the driver's record, parsed.
  def recorded_run(dir, number)
    JSON.parse((Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "#{number}.json").read)
  end

  def build_record_at(dir)
    Dev::Plan::BuildRecord.open(Pathname(dir) / "builds" / "20261223T100000Z-ab12")
  end

  # Another driver's record beside this driver's, as a finished or dead driver of demo#2 left it.
  def other_driver_record(dir, id:, pid:)
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#2"), pid: pid, command: "dev plan build #{REPO}#2 --local", started_at: Time.utc(2026, 12, 23, 9), checkout: Pathname("/src/demo"),
    )
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds").create(id: id, driver: facts)
  end

  # A run record as another driver writes one: ended with `outcome`, or in flight when nil.
  def run_record(node, dispatch_id:, outcome:, at:, dir:)
    Dev::Plan::BuildRecord::RunRecord.new(
      ref: node, dispatch_id: dispatch_id, status: outcome ? Run::Status::Completed : Run::Status::InProgress, outcome: outcome,
      exit_status: outcome && 1, pid: 4242, dispatched_at: at, ended_at: outcome && at + 60,
      worktree: outcome == Run::Outcome::Failure ? Pathname("/src/demo/.git/dev/worktrees/#{node.number}") : nil, log: dir / "#{node.number}.log",
    )
  end

  test "a driver's pass is framed by the plan's ref alone when the dispatch carries no title" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _children = build_env(dir, ui: ui)

    When
    executor.dispatch(dispatch(node: nil, plan: "demo#4"))
    executor.wait(timeout: TICK)

    Then
    ui.rows.first == [:frame, "demo#4", 0]
    echoes(ui).map { |_kind, text, _depth| text } == ["pass of d3mlabs/demo#4 begins", "pass of d3mlabs/demo#4 ends"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A Ui that notes, at each echo, whether the child had already written
  # its second line — the marker it touches just before.
  class ObservingUi < RecordingUi
    attr_reader :observed

    def initialize(marker)
      super()
      @marker = marker
      @observed = []
    end

    def echo(text)
      @observed << [text, @marker.exist?]
      super
    end
  end

  test "a child's output streams as it arrives, not at exit: the first line is echoed before the child writes its second" do
    Given "a child that says one line, idles a look, marks, then says another"
    dir = Dir.mktmpdir("dev-plan-exec-")
    marker = Pathname(dir) / "second-written"
    ui = ObservingUi.new(marker)
    children = FakeChildren.new { ["first\n", -> { FileUtils.touch(marker) }, "second\n", 0] }
    executor, _children = build_env(dir, ui: ui, children: children)

    When
    executor.dispatch(dispatch)
    executor.wait(timeout: TICK)

    Then
    ui.observed == [["first", false], ["second", true]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a partial last line, a CR-redrawn line and a child's `{{` are echoed as the terminal would show them, the log drained to the child's exit" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    children = FakeChildren.new do
      ["Fetching  10%\rFetching  60%\rFetching 100%\n", "crlf line\r\n", "rendering {{foo:bar}}\n", "no newline at the end", 0]
    end
    executor, _children = build_env(dir, ui: ui, children: children)

    When
    executor.dispatch(dispatch)
    executor.wait(timeout: TICK)

    Then
    echoes(ui).map { |_kind, text, _depth| text } == ["Fetching 100%", "crlf line", "rendering {{foo:bar}}", "no newline at the end"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a child's non-ASCII line is echoed as UTF-8 under the node prefix, and a chunk split mid-codepoint is joined, not scrubbed" do
    Given "two passes (so the `│` prefix applies to the frame of both), each writing a glyph, an em dash, and a codepoint split across two writes"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    children = FakeChildren.new { ["\xE2\x9C\x93 done \xE2\x80\x94 ok\n".b, "\xE2\x9C".b, "\x93 split\n".b, 0] }
    executor, _children = build_env(dir, ui: ui, children: children)

    When
    executor.dispatch(dispatch(node: "demo#7"))
    executor.dispatch(dispatch(node: "demo#8"))
    executor.wait(timeout: TICK)
    executor.wait(timeout: TICK) until !executor.in_flight?

    Then "the first frame holds both and its lines carry the prefix joined to UTF-8; every line of either pass arrives whole"
    first_title, first_lines = frames(ui).fetch(0)
    first_title == "demo#7 · demo#8"
    first_lines.include?("demo#7 │ ✓ done — ok")
    lines = echoes(ui).map { |_kind, text, _depth| text }
    lines.map { |line| line.delete_prefix("demo#7 │ ").delete_prefix("demo#8 │ ") }.sort == ["✓ done — ok", "✓ done — ok", "✓ split", "✓ split"]
    lines.all? { |line| line.encoding == Encoding::UTF_8 && line.valid_encoding? }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pass whose exited child left a grandchild holding the pipe is finished at the exit, what was written echoed, the pipe let go" do
    Given "a child process that says a line, leaves a sleeper on its pipe, and exits"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _fake = build_process_env(dir, ui: ui, script: <<~SH)
      #!/bin/sh
      echo "left a sleeper behind"
      sleep 3 &
      exit 0
    SH

    When
    executor.dispatch(dispatch)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    executor.wait(timeout: TICK)
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    Then
    waited < 2
    executor.in_flight? == false
    echoes(ui).map { |_kind, text, _depth| text } == ["left a sleeper behind"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "wait returns at the tick with the pass still running, what it said so far relayed; the next wait frames it again and ends it (dev#1178)" do
    Given "a child that holds until told"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    clock = FakeClock.new
    executor, children = build_env(dir, ui: ui, children: holding_children, clock: clock)
    dispatched = dispatch(node: "demo#7", title: "Base")

    When "one tick passes with the child holding; then the hold lifts and the next wait runs"
    executor.dispatch(dispatched)
    started = clock.now
    executor.wait(timeout: 1)
    waited = clock.now - started
    status_at_tick = executor.status([dispatched.node]).fetch(dispatched.node).status
    in_flight_at_tick = executor.in_flight?
    children.release
    executor.wait(timeout: TICK)

    Then "the first wait took the tick and left the pass running, its first line already echoed; the second ended it in a frame of its own"
    waited >= 1
    status_at_tick == Run::Status::InProgress
    in_flight_at_tick
    frames(ui) == [
      ["demo#7  Base", ["pass of d3mlabs/demo#7 begins"]],
      ["demo#7  Base", ["pass of d3mlabs/demo#7 ends"]],
    ]
    executor.status([dispatched.node]).fetch(dispatched.node).outcome == Run::Outcome::Success
    !executor.in_flight?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "wait on another driver's lock alone returns at the tick with the lock still held (dev#1178)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    clock = FakeClock.new
    executor, _children = build_env(dir, clock: clock)
    locks = Pathname(dir) / "locks"
    FileUtils.mkdir_p(locks)
    foreign = File.open(locks / "d3mlabs--demo--7.lock", File::RDWR | File::CREAT, 0o644)
    foreign.flock(File::LOCK_EX)
    dispatched = dispatch(node: "demo#7")

    When
    executor.dispatch(dispatched)
    started = clock.now
    executor.wait(timeout: 1)
    waited = clock.now - started

    Then
    waited >= 1
    executor.in_flight?
    executor.status([dispatched.node]).fetch(dispatched.node).url == Dev::Plan::InProcessExecutor::FOREIGN_RUN_URL

    Cleanup
    foreign&.close
    FileUtils.rm_rf(dir)
  end

  test "a frame holding several passes names each in its title and prefixes every line with its pass; a frame of one pass has no prefix" do
    Given "two passes at once, each holding so both are running when the first lines arrive"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, children = build_env(dir, ui: ui, children: holding_children)
    first = dispatch(node: "demo#7", title: "Base")
    second = dispatch(node: "other#8", title: "Dependent")

    When
    executor.dispatch(first)
    executor.dispatch(second)
    children.release
    executor.wait(timeout: TICK)
    executor.wait(timeout: TICK) until !executor.in_flight?

    Then "the first frame names both and every line in it names its pass; a later frame of the one left, if any, has neither"
    frames(ui).fetch(0).fetch(0) == "demo#7  Base · other#8  Dependent"
    frames(ui).all? do |title, lines|
      if title.include?(" · ")
        lines.all? { |line| line.match?(/\A(demo#7|other#8) │ pass of d3mlabs\/(demo#7|other#8) (begins|ends)\z/) }
      else
        lines.all? { |line| line.match?(/\Apass of d3mlabs\/(demo#7|other#8) (begins|ends)\z/) }
      end
    end
    echoes(ui).size == 4
    echoes(ui).all? { |_kind, _text, depth| depth == 1 }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a child exiting #{code} is a run that #{label}, carrying no worktree when the pass left none" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    children = FakeChildren.new { |start| FakeChildren.pass_of(start.ref, code: code) }
    executor, _children = build_env(dir, children: children)
    dispatched = dispatch

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    executor.status([dispatched.node]).fetch(dispatched.node) ==
      Run.new(
        status: Run::Status::Completed, outcome: outcome, url: "local:#{dispatched.id}", worktree: nil,
        log: Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log", exit_status: code,
      )

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    code | label                        | outcome
    0    | "succeeded"                  | Run::Outcome::Success
    75   | "could not take its turn"    | Run::Outcome::Busy
    1    | "failed"                     | Run::Outcome::Failure
  end

  test "a node pass's run names its worktree under the node repo's common dir from the start, and a failed child that kept it still does once it ended" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    worktree = Pathname(dir) / "src" / "github.com" / "d3mlabs" / "other" / ".git" / "dev" / "worktrees" / "7"
    children = FakeChildren.new { |start| ["pass of #{start.ref} begins\n", -> { FileUtils.mkdir_p(worktree) }, 1] }
    executor, _children = build_env(dir, children: children)
    dispatched = dispatch(node: "other#7")

    When
    in_flight = executor.dispatch(dispatched)
    recorded_in_flight = build_record_at(dir).runs.fetch(0)
    executor.wait(timeout: TICK)

    Then "the path is the pass's before the child made it: the record names where to look while the pass runs"
    in_flight.worktree == worktree
    recorded_in_flight.worktree == worktree
    executor.status([dispatched.node]).fetch(dispatched.node).worktree == worktree

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a child that removed its worktree as a pass with a PR does has none on the run once it ended, for a worktree it named while running" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, = build_env(dir)
    dispatched = dispatch(node: "other#7")

    When
    in_flight = executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    !in_flight.worktree.nil?
    executor.status([dispatched.node]).fetch(dispatched.node).worktree.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan driver's run names no worktree at any point" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, = build_env(dir)
    dispatched = dispatch(node: nil, plan: "demo#4")

    When
    in_flight = executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    in_flight.worktree.nil?
    executor.status([dispatched.plan]).fetch(dispatched.plan).worktree.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver runs `dev plan build-driver` in the driver's own checkout under the id it was dispatched by, the cap and model carried and no selection flag (dev#1163, dev#1161)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir, jobs: 3)
    dispatched = dispatch(node: nil, plan: "demo#4", model: "opus")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)
    started = children.start_of(dispatched)

    Then
    started.argv == ["dev", "plan", "build-driver", "d3mlabs/demo#4", "--record", dispatched.id, "--jobs", "3", "--model", "opus"]
    started.chdir == Pathname(dir) / "repo"
    started.env.fetch("DEV_PLAN_MODEL") == "opus"
    executor.status([dispatched.plan]).fetch(dispatched.plan).outcome == Run::Outcome::Success

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver started with no cap in effect receives no --jobs: it runs its own frontier whole (dev#1153)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir)
    dispatched = dispatch(node: nil, plan: "demo#4")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    children.start_of(dispatched).argv == ["dev", "plan", "build-driver", "d3mlabs/demo#4", "--record", dispatched.id]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "with no cap every dispatched node starts at once: three ready nodes are three passes running together (dev#1153)" do
    Given "children that hold until told"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, children = build_env(dir, ui: ui, children: holding_children)
    dispatches = [dispatch(node: "demo#7"), dispatch(node: "demo#8"), dispatch(node: "other#9")]

    When "all three are dispatched while the hold is on"
    runs = dispatches.map { |dispatched| executor.dispatch(dispatched) }
    started_while_held = dispatches.map { |dispatched| children.started?(dispatched) }
    children.release
    executor.wait(timeout: TICK)
    executor.wait(timeout: TICK) until !executor.in_flight?

    Then "each was in progress, its child started, before any finished; the first frame held all three"
    runs.map(&:status) == [Run::Status::InProgress, Run::Status::InProgress, Run::Status::InProgress]
    started_while_held == [true, true, true]
    frames(ui).fetch(0).fetch(0) == "demo#7 · demo#8 · other#9"
    executor.status(dispatches.map(&:node)).values.map(&:outcome) == [Run::Outcome::Success] * 3

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a cap of two holds the third of three ready nodes until one finishes (dev#1153)" do
    Given "children that hold until told"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir, jobs: 2, children: holding_children)
    first = dispatch(node: "demo#7")
    second = dispatch(node: "demo#8")
    third = dispatch(node: "other#9")

    When "all three are dispatched; then the hold lifts and the running two end"
    statuses_at_dispatch = [first, second, third].map { |dispatched| executor.dispatch(dispatched).status }
    started_while_held = [first, second, third].map { |dispatched| children.started?(dispatched) }
    children.release
    executor.wait(timeout: TICK)
    third_started_after_one_ended = children.started?(third)
    third_status_after_one_ended = executor.status([third.node]).fetch(third.node).status
    executor.wait(timeout: TICK) until !executor.in_flight?

    Then "two ran while the third queued; the third started as a slot freed, and every one ended"
    statuses_at_dispatch == [Run::Status::InProgress, Run::Status::InProgress, Run::Status::Queued]
    started_while_held == [true, true, false]
    third_started_after_one_ended
    third_status_after_one_ended == Run::Status::InProgress
    executor.status([first.node, second.node, third.node]).values.map(&:outcome) == [Run::Outcome::Success] * 3

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a cap of one runs the passes in sequence: the rest queue, each starting as one finishes" do
    Given "children that hold until told"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir, jobs: 1, children: holding_children)
    first = dispatch(node: "demo#7")
    second = dispatch(node: "demo#8")

    When "both are dispatched; then the hold lifts and the first ends"
    first_run = executor.dispatch(first)
    second_run = executor.dispatch(second)
    in_flight_while_held = executor.in_flight?
    second_started_while_held = children.started?(second)
    children.release
    executor.wait(timeout: TICK)
    after_first = executor.status([first.node, second.node]).transform_values(&:status)
    executor.wait(timeout: TICK)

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

  test "stop interrupts every pass running, drains and ends each, drops the queued ones with their locks, and answers the nodes whose pass it ended (dev#1161)" do
    Given "a cap of one: a pass in a child process that says it began before it marks that it started, then holds; a pass queued behind it"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    # The mark after the echo: `started?` returns on the mark, and the
    # stop that follows must find the one line already on the pipe.
    fake = Pathname(dir) / "fake"
    executor, _fake = build_process_env(dir, jobs: 1, ui: ui, script: <<~SH)
      #!/bin/sh
      trap 'exit 130' INT
      echo "pass of $DEV_PLAN_NODE begins"
      touch "#{fake}/argv.$DEV_PLAN_DISPATCH_ID"
      while [ -f "#{fake}/hold" ]; do sleep 0.02; done
      exit 0
    SH
    FileUtils.touch(fake / "hold")
    first = dispatch(node: "demo#7")
    second = dispatch(node: "demo#8")
    executor.dispatch(first)
    executor.dispatch(second)
    started?(fake, first)

    When
    stopped = executor.stop
    after = executor.status([first.node, second.node])
    lock_after = File.open(Pathname(dir) / "locks" / "d3mlabs--demo--8.lock", File::RDWR | File::CREAT, 0o644)
    second_lock_free = lock_after.flock(File::LOCK_EX | File::LOCK_NB)

    Then "the running pass ended on the interrupt, its output in its log and its run record saying so; the queued one never ran and is nobody's, " \
         "its run record taken back (dev#1179); nothing is in flight"
    stopped == [first.node]
    after.fetch(first.node).status == Run::Status::Completed
    after.fetch(first.node).outcome == Run::Outcome::Failure
    after[second.node].nil?
    !(fake / "argv.#{second.id}").exist?
    second_lock_free == 0
    !executor.in_flight?
    echoes(ui) == [[:echo, "pass of d3mlabs/demo#7 begins", 0]]
    (Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log").read == "pass of d3mlabs/demo#7 begins\n"
    recorded_run(dir, 7).values_at("status", "outcome") == ["completed", "failure"]
    !(Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "8.json").exist?

    Cleanup
    lock_after.close
    FileUtils.rm_rf(dir)
  end

  test "a node whose lock another driver holds is read as running and not started; its release ends the wait" do
    Given "another process's lock on the node"
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir)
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
    executor.wait(timeout: TICK)

    Then "no child ran and the node read as another driver's run; after the release nothing is in flight and " \
         "the executor knows no run for the node — the store says what it became"
    run == Run.new(status: Run::Status::InProgress, outcome: nil, url: Dev::Plan::InProcessExecutor::FOREIGN_RUN_URL)
    !children.started?(dispatched)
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
    executor, _children = build_env(dir)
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

  test "a pass holds its node's lock itself, so it outlives a driver that dies: another driver reads the node running off the dead driver's record, says so once, starts nothing, and reads the node as unrun once the pass ends (dev#1222)" do
    Given "a driver in a child process that dispatches demo#7 and dies mid-pass, the pass held; the lock's descriptor named on the pass's environment"
    dir = Dir.mktmpdir("dev-plan-exec-")
    fake = Pathname(dir) / "fake"
    FileUtils.mkdir_p(fake)
    (fake / "hold").write("")
    driver = fork do
      executor, _fake = build_process_env(dir)
      dispatched = dispatch(node: "demo#7")
      executor.dispatch(dispatched)
      sleep(POLL) until (fake / "argv.#{dispatched.id}").exist?
      exit!(0)
    end
    Process.wait(driver)
    dead_record = Dev::Plan::BuildRecord.open(Pathname(dir) / "builds" / "20261223T100000Z-ab12")
    pass_pid = dead_record.runs.fetch(0).pid
    locks = Dev::Plan::NodeLocks.new(dir: Pathname(dir) / "locks")
    ui = RecordingUi.new
    second, _fake = build_process_env(dir, ui: ui, id: "20261223T100100Z-cd34")

    When "the second driver reads the node while the pass runs on; then the pass is let end"
    lock_while_orphaned = locks.acquire(ref("demo#7"))
    dispatched_again = second.dispatch(dispatch(node: "demo#7"))
    while_orphaned = second.status([ref("demo#7")]).fetch(ref("demo#7"))
    second.status([ref("demo#7")])
    FileUtils.rm_f(fake / "hold")
    second.wait(timeout: TICK)
    after = second.status([ref("demo#7")])

    Then "the pass held the lock after its driver died and was handed the descriptor's number; the node read running, said once; once ended, the executor knows no run — GitHub says what it became; " \
         "what the pass wrote after its driver died is in its log — its output is the file, not the driver"
    !dead_record.alive?
    lock_while_orphaned.nil?
    (dead_record.dir / "7.log").read == "pass of d3mlabs/demo#7 begins\npass of d3mlabs/demo#7 ends\n"
    recorded(fake, "env", dead_record_dispatch(dead_record)).lines.one? { |line| line.match?(/\A#{Dev::Plan::NodeLocks::FD_ENV}=\d+\n\z/) }
    dispatched_again.url == Dev::Plan::InProcessExecutor::FOREIGN_RUN_URL
    while_orphaned.status == Run::Status::InProgress
    ui.rows == [
      [
        :note,
        "{{!}} demo#7: its pass under #{dead_record.dir} outlived its driver — the driver of build 20261223T100000Z-ab12 (pid #{driver}) is gone; " \
          "the pass (pid #{pass_pid}) holds the node until it ends, and what it leaves on GitHub is then the node's state",
        0,
      ],
    ]
    !second.in_flight?
    after == {}

    Cleanup
    FileUtils.rm_f(fake / "hold")
    FileUtils.rm_rf(dir)
  end

  # The dispatch a dead driver's only run record was of, by its id alone — enough for `recorded`.
  def dead_record_dispatch(record)
    Struct.new(:id).new(record.runs.fetch(0).dispatch_id)
  end

  test "dispatching a node already in flight answers its run without a second child" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, children = build_env(dir, children: holding_children)
    first = dispatch(node: "demo#7")
    again = dispatch(node: "demo#7")

    When
    first_run = executor.dispatch(first)
    again_run = executor.dispatch(again)

    Then
    again_run == first_run
    !children.started?(again)
    children.starts.size == 1

    Cleanup
    children.release
    executor&.wait(timeout: TICK)
    FileUtils.rm_rf(dir)
  end

  test "a node of a repo with no checkout here is not runnable, and dispatching it anyway is refused naming the clone" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _children = build_env(dir)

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
    Dev::Plan::NodeLocks.default_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-locks")
    Dev::Plan::NodeLocks.default_dir(env: { "XDG_STATE_HOME" => "" }) == Pathname(Dir.home) / ".local/state/dev/plan-locks"
    Dev::Plan::NodeLocks.default_dir(env: {}) == Pathname(Dir.home) / ".local/state/dev/plan-locks"
  end
end

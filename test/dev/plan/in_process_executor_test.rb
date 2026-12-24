# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/recording_ui"

# The in-process executor against real subprocesses and real lock files:
# a fake `dev` script records how it was run, says one line on stdout
# and one on stderr, and exits as the test scripted, holding while a
# `hold` file exists.
transform!(RSpock::AST::Transformation)
class Dev::Plan::InProcessExecutorTest < Minitest::Test
  Run = Dev::Plan::Run
  REPO = "d3mlabs/demo"
  OTHER = "d3mlabs/other"
  POLL = 0.05
  # A tick no pass here outlasts: what the wait is bounded by when the
  # test is about the pass, not the tick.
  TICK = 60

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
  # `dev clone` layout — real repositories, read for their common dir —
  # a fake `dev`, a locks dir — all under `dir`. Returns [executor, fake]
  # where `fake` is where the script records. The script leaves a
  # worktree at the node's path when a `keep-worktree` file exists, as a
  # failed pass does, and runs `script:` instead of its own body when given.
  # `jobs:` is the cap; none by default, as the verb's default is (dev#1153).
  # An interrupt ends the script as it ends a pass (`dev plan build-node`
  # is a Ruby, which dies on one): the trap, because a shell waiting on a
  # foreground child defers the signal to the child's end and then
  # carries on unless told.
  def build_env(dir, jobs: nil, ui: RecordingUi.new, script: nil)
    project = Pathname(dir) / "repo"
    search_root = Pathname(dir) / "src"
    other = search_root / "github.com" / "d3mlabs" / "other"
    [project, other].each { |checkout| system("git", "init", "-q", checkout.to_s, exception: true) }
    fake = Pathname(dir) / "fake"
    FileUtils.mkdir_p(fake)
    dev = fake / "dev"
    dev.write(script || <<~SH)
      #!/bin/sh
      trap 'exit 130' INT
      printf '%s\\n' "$*" > "#{fake}/argv.$DEV_PLAN_DISPATCH_ID"
      pwd -P > "#{fake}/cwd.$DEV_PLAN_DISPATCH_ID"
      env | grep -e '^DEV_PLAN_' -e '^__shadowenv_data' | sort > "#{fake}/env.$DEV_PLAN_DISPATCH_ID"
      echo "pass of ${DEV_PLAN_NODE:-$DEV_PLAN_PLAN} begins"
      if [ -f "#{fake}/keep-worktree" ]; then mkdir -p ".git/dev/worktrees/${DEV_PLAN_NODE##*#}"; fi
      while [ -f "#{fake}/hold" ]; do sleep 0.02; done
      echo "pass of ${DEV_PLAN_NODE:-$DEV_PLAN_PLAN} ends" >&2
      if [ -f "#{fake}/exit" ]; then exit "$(cat "#{fake}/exit")"; fi
      exit 0
    SH
    dev.chmod(0o755)
    checkouts = Dev::Plan::Checkouts.new(project_root: project, origin_repo: REPO, search_root: search_root)
    executor = Dev::Plan::InProcessExecutor.new(
      checkouts: checkouts, ui: ui, jobs: jobs, dev: [dev.to_s], locks_dir: Pathname(dir) / "locks", poll_interval: POLL,
      record: build_record(dir),
    )
    [executor, fake]
  end

  # The driver's record under `dir`, where the executor writes each pass's log.
  def build_record(dir)
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.now, checkout: Pathname(dir) / "repo",
    )
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds").create(id: "20261223T100000Z-ab12", driver: facts)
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

  # Whether the dispatch's child started — its argv recorded — within
  # the bound: a started child writes it at once, a queued one never, so
  # the bound is met only by the latter.
  def started?(fake, dispatch, within: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    loop do
      return true if (fake / "argv.#{dispatch.id}").exist?
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep(POLL)
    end
  end

  test "dispatch runs the node's pass in its repo's checkout, the dispatch and the records' root on the environment, the harness's shadowenv record removed" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    dispatched = dispatch(node: "other#7", bases: ["ai/5-base"])
    log = Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log"

    When
    run = executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then "the run is local, named by the dispatch id, its log under the driver's record, and ends in success"
    run == Run.new(status: Run::Status::InProgress, outcome: nil, url: "local:#{dispatched.id}", log: log)
    executor.status([dispatched.node]) ==
      { dispatched.node => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Success, url: "local:#{dispatched.id}", log: log) }
    !executor.in_flight?
    recorded(fake, "argv", dispatched) == "plan build-node d3mlabs/demo#1 d3mlabs/other#7\n"
    recorded(fake, "cwd", dispatched).chomp == File.realpath(File.join(dir, "src", "github.com", "d3mlabs", "other"))
    recorded(fake, "env", dispatched) == <<~ENV
      DEV_PLAN_BASES=ai/5-base
      DEV_PLAN_BUILDS_DIR=#{Pathname(dir) / "builds"}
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

  test "a pass's output — stdout and stderr both — is echoed through the driver's Ui inside a frame titled with the node's ref and title, every line one level under it, no prefix in a frame of one pass (dev#1152), and written as delivered to the pass's log under the record (dev#1155)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _fake = build_env(dir, ui: ui)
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

  test "a sub-plan's driver has no log of its own under the parent's record: its passes' logs are under its own" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _fake = build_env(dir)
    dispatched = dispatch(node: nil, plan: "demo#4")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    executor.status([dispatched.plan]).fetch(dispatched.plan).log.nil?
    (Pathname(dir) / "builds" / "20261223T100000Z-ab12").children.map { |path| path.basename.to_s }.sort == ["driver.json", "stream.ndjson"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a driver's pass is framed by the plan's ref alone when the dispatch carries no title" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _fake = build_env(dir, ui: ui)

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
    Given "a child that says one line, sleeps well past the poll interval, marks, then says another"
    dir = Dir.mktmpdir("dev-plan-exec-")
    marker = Pathname(dir) / "second-written"
    ui = ObservingUi.new(marker)
    executor, _fake = build_env(dir, ui: ui, script: <<~SH)
      #!/bin/sh
      echo first
      sleep #{POLL * 8}
      touch "#{marker}"
      echo second
    SH

    When
    executor.dispatch(dispatch)
    executor.wait(timeout: TICK)

    Then
    ui.observed == [["first", false], ["second", true]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a partial last line, a CR-redrawn line and a child's `{{` are echoed as the terminal would show them, the pipe drained to the child's exit" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _fake = build_env(dir, ui: ui, script: <<~'SH')
      #!/bin/sh
      printf 'Fetching  10%%\rFetching  60%%\rFetching 100%%\n'
      printf 'crlf line\r\n'
      printf 'rendering {{foo:bar}}\n'
      printf 'no newline at the end'
    SH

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
    executor, _fake = build_env(dir, ui: ui, script: <<~'SH')
      #!/bin/sh
      printf '\342\234\223 done \342\200\224 ok\n'
      printf '\342\234'
      sleep 0.2
      printf '\223 split\n'
    SH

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
    Given "a child that says a line, leaves a sleeper on its pipe, and exits"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, _fake = build_env(dir, ui: ui, script: <<~SH)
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
    executor, fake = build_env(dir, ui: ui)
    FileUtils.touch(fake / "hold")
    dispatched = dispatch(node: "demo#7", title: "Base")

    When "one tick passes with the child holding; then the hold lifts and the next wait runs"
    executor.dispatch(dispatched)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    executor.wait(timeout: 1)
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    status_at_tick = executor.status([dispatched.node]).fetch(dispatched.node).status
    in_flight_at_tick = executor.in_flight?
    FileUtils.rm_f(fake / "hold")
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
    FileUtils.rm_f(File.join(dir, "fake", "hold"))
    FileUtils.rm_rf(dir)
  end

  test "wait on another driver's lock alone returns at the tick with the lock still held (dev#1178)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, _fake = build_env(dir)
    locks = Pathname(dir) / "locks"
    FileUtils.mkdir_p(locks)
    foreign = File.open(locks / "d3mlabs--demo--7.lock", File::RDWR | File::CREAT, 0o644)
    foreign.flock(File::LOCK_EX)
    dispatched = dispatch(node: "demo#7")

    When
    executor.dispatch(dispatched)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    executor.wait(timeout: 1)
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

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
    executor, fake = build_env(dir, ui: ui)
    FileUtils.touch(fake / "hold")
    first = dispatch(node: "demo#7", title: "Base")
    second = dispatch(node: "other#8", title: "Dependent")

    When
    executor.dispatch(first)
    executor.dispatch(second)
    FileUtils.rm_f(fake / "hold")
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
    executor, fake = build_env(dir)
    (fake / "exit").write(code.to_s)
    dispatched = dispatch

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    executor.status([dispatched.node]).fetch(dispatched.node) ==
      Run.new(
        status: Run::Status::Completed, outcome: outcome, url: "local:#{dispatched.id}", worktree: nil,
        log: Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log",
      )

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
    executor.wait(timeout: TICK)

    Then
    in_flight.worktree.nil?
    executor.status([dispatched.node]).fetch(dispatched.node).worktree ==
      Pathname(dir) / "src" / "github.com" / "d3mlabs" / "other" / ".git" / "dev" / "worktrees" / "7"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver runs `dev plan build-driver` in the driver's own checkout under the id it was dispatched by, the cap and model carried and no selection flag (dev#1163, dev#1161)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir, jobs: 3)
    dispatched = dispatch(node: nil, plan: "demo#4", model: "opus")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    recorded(fake, "argv", dispatched) == "plan build-driver d3mlabs/demo#4 --record #{dispatched.id} --jobs 3 --model opus\n"
    recorded(fake, "cwd", dispatched).chomp == File.realpath(File.join(dir, "repo"))
    recorded(fake, "env", dispatched).include?("DEV_PLAN_MODEL=opus\n")
    executor.status([dispatched.plan]).fetch(dispatched.plan).outcome == Run::Outcome::Success

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver started with no cap in effect receives no --jobs: it runs its own frontier whole (dev#1153)" do
    Given
    dir = Dir.mktmpdir("dev-plan-exec-")
    executor, fake = build_env(dir)
    dispatched = dispatch(node: nil, plan: "demo#4")

    When
    executor.dispatch(dispatched)
    executor.wait(timeout: TICK)

    Then
    recorded(fake, "argv", dispatched) == "plan build-driver d3mlabs/demo#4 --record #{dispatched.id}\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "with no cap every dispatched node starts at once: three ready nodes are three passes running together (dev#1153)" do
    Given "children that hold until told"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    executor, fake = build_env(dir, ui: ui)
    FileUtils.touch(fake / "hold")
    dispatches = [dispatch(node: "demo#7"), dispatch(node: "demo#8"), dispatch(node: "other#9")]

    When "all three are dispatched while the hold is on"
    runs = dispatches.map { |dispatched| executor.dispatch(dispatched) }
    started_while_held = dispatches.map { |dispatched| started?(fake, dispatched) }
    FileUtils.rm_f(fake / "hold")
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
    executor, fake = build_env(dir, jobs: 2)
    FileUtils.touch(fake / "hold")
    first = dispatch(node: "demo#7")
    second = dispatch(node: "demo#8")
    third = dispatch(node: "other#9")

    When "all three are dispatched; then the hold lifts and the running two end"
    statuses_at_dispatch = [first, second, third].map { |dispatched| executor.dispatch(dispatched).status }
    started_while_held = [started?(fake, first), started?(fake, second), (fake / "argv.#{third.id}").exist?]
    FileUtils.rm_f(fake / "hold")
    executor.wait(timeout: TICK)
    third_started_after_one_ended = started?(fake, third)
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
    Given "a cap of one: a pass that says it began before it marks that it started, then holds; a pass queued behind it"
    dir = Dir.mktmpdir("dev-plan-exec-")
    ui = RecordingUi.new
    # The mark after the echo: `started?` returns on the mark, and the
    # stop that follows must find the one line already on the pipe.
    fake = Pathname(dir) / "fake"
    executor, _fake = build_env(dir, jobs: 1, ui: ui, script: <<~SH)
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

    Then "the running pass ended on the interrupt, its output in its log; the queued one never ran and is nobody's; nothing is in flight"
    stopped == [first.node]
    after.fetch(first.node).status == Run::Status::Completed
    after.fetch(first.node).outcome == Run::Outcome::Failure
    after[second.node].nil?
    !(fake / "argv.#{second.id}").exist?
    second_lock_free == 0
    !executor.in_flight?
    echoes(ui) == [[:echo, "pass of d3mlabs/demo#7 begins", 0]]
    (Pathname(dir) / "builds" / "20261223T100000Z-ab12" / "7.log").read == "pass of d3mlabs/demo#7 begins\n"

    Cleanup
    lock_after.close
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
    executor.wait(timeout: TICK)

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
    executor&.wait(timeout: TICK)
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

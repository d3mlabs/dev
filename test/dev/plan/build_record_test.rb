# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"

# What a local driver leaves under the state dir (dev#1155), read back
# from real files: the facts, the stream tailed by offset, the logs, and
# where the driver is — running, finished, abandoned.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BuildRecordTest < Minitest::Test
  REPO = "d3mlabs/demo"
  ID = "20261223T100000Z-ab12"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  def driver(pid: Process.pid, started_at: Time.utc(2026, 12, 23, 15, 0, 0), ref: self.ref("demo#1"))
    Dev::Plan::BuildRecord::Driver.new(
      ref: ref, pid: pid, command: "dev plan build #{ref} --local", started_at: started_at, checkout: Pathname("/src/demo"),
    )
  end

  def state_event(text, state)
    node = Dev::Plan::Node.new(
      ref: ref(text), title: "Node", body: Dev::Plan::Body.parse("# Node\n", owner_repo: REPO), parent: ref("demo#1"),
    )
    Dev::Plan::BuildEvent::NodeState.new(node: node, derived: Dev::Plan::Derivation::Derived.new(state: state), run: nil, external: false)
  end

  def tally_event(built: [])
    Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: built.to_h { |text| [ref(text), Dev::Plan::State::Built] })
  end

  test "the state home is $XDG_STATE_HOME/dev when set, ~/.local/state/dev otherwise; the records and the locks hang off it" do
    Expect
    Dev::Plan::StateHome.dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev")
    Dev::Plan::StateHome.dir(env: { "XDG_STATE_HOME" => "" }) == Pathname(Dir.home) / ".local/state/dev"
    Dev::Plan::StateHome.dir(env: {}) == Pathname(Dir.home) / ".local/state/dev"
    Dev::Plan::BuildRecords.default_root(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-builds")
    Dev::Plan::BuildRecords.default_root(env: { "XDG_STATE_HOME" => "/var/tmp/state", "DEV_PLAN_BUILDS_DIR" => "/parent/builds" }) == Pathname("/parent/builds")
    Dev::Plan::BuildRecords.default_root(env: { "DEV_PLAN_BUILDS_DIR" => "" }) == Pathname(Dir.home) / ".local/state/dev/plan-builds"
    Dev::Plan::IssueLocks.nodes_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-locks")
  end

  test "create writes driver.json whole — nothing staged left beside it — and an empty stream; open reads the facts back; the id is the directory's name" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds")

    When
    created = records.create(id: ID, driver: driver)
    opened = Dev::Plan::BuildRecord.open(Pathname(dir) / "builds" / ID)

    Then
    created.id == ID
    created.dir.children.map { |child| child.basename.to_s }.sort == ["driver.json", "stream.ndjson"]
    created.stream_path.read == ""
    JSON.parse((created.dir / "driver.json").read) == {
      "ref" => "#{REPO}#1", "pid" => Process.pid, "command" => "dev plan build #{REPO}#1 --local",
      "started_at" => "2026-12-23T15:00:00Z", "checkout" => "/src/demo", "attended" => false, "reach" => false, "local" => false, "rework" => nil,
      "identity" => nil,
    }
    opened.driver.to_h == driver.to_h
    opened.log_path(7) == Pathname(dir) / "builds" / ID / "7.log"
    opened.events == []
    opened.tally.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "append writes each event as its --json line; events_after tails from an offset, a line still being written left for the next read" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver)
    first = state_event("demo#10", Dev::Plan::State::Running)

    When
    record.append(first)
    events, offset = record.events_after(0)
    record.append(state_event("demo#10", Dev::Plan::State::Built))
    record.stream_path.open("a") { |stream| stream.write('{"schema":"dev-plan-build/1","event":"state","ref":"part') }
    later, later_offset = record.events_after(offset)

    Then
    events == [JSON.parse(first.json)]
    offset == first.json.bytesize
    later.map { |event| event.fetch("state") } == ["built"]
    later_offset == record.stream_path.read.byteindex('{"schema":"dev-plan-build/1","event":"state","ref":"part')
    record.events.size == 2

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "status: running while the driver lives without a tally, finished once the tally is written, abandoned when the driver is gone" do
    Given "a record of this process, one of a pid nothing has, and one of pid 1 — alive, whether or not this user may signal it"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    alive = records.create(id: ID, driver: driver)
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    dead = records.create(id: "20261223T100100Z-cd34", driver: driver(pid: dead_pid))
    init = records.create(id: "20261223T100200Z-ef56", driver: driver(pid: 1))

    When
    before = [alive.status, dead.status, init.status]
    alive.append(tally_event(built: ["demo#10"]))

    Then
    before == [Dev::Plan::BuildRecord::Status::Running, Dev::Plan::BuildRecord::Status::Abandoned, Dev::Plan::BuildRecord::Status::Running]
    alive.status == Dev::Plan::BuildRecord::Status::Finished
    alive.tally.fetch("built") == ["#{REPO}#10"]
    dead.last_event_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "paused? is the `paused` file's presence: pause writes it, unpause removes it, another process reads it back; the status is running either way (dev#1225)" do
    Given "a record of this process, and the same record opened as a board would"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    record = records.create(id: ID, driver: driver)
    reader = Dev::Plan::BuildRecord.open(record.dir)

    When
    before = [record.paused?, reader.paused?]
    record.pause
    while_paused = [record.paused?, reader.paused?, record.status, (record.dir / "paused").file?]
    record.unpause
    record.unpause

    Then "absent at creation; present and read by both once set; gone once lifted, lifting twice harmless"
    before == [false, false]
    while_paused == [true, true, Dev::Plan::BuildRecord::Status::Running, true]
    record.paused? == false
    reader.paused? == false
    record.dir.children.map { |path| path.basename.to_s }.sort == ["driver.json", "stream.ndjson"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "wake is the `wake` file's mtime: absent until touched, moved by each touch, never written into; another process reads it back; the status is running throughout (dev#1281)" do
    Given "a record of this process, and the same record opened as a driver would"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    record = records.create(id: ID, driver: driver)
    reader = Dev::Plan::BuildRecord.open(record.dir)

    When
    before = [record.woken_at, reader.woken_at]
    record.wake
    first = reader.woken_at
    # A second touch within the first's clock tick would read as no move: the file is dated back first, as time would.
    record.wake_path.utime(first - 10, first - 10)
    dated_back = reader.woken_at
    record.wake
    second = reader.woken_at

    Then "no mtime before the first touch; one both read after it; the next touch moves it on; the file empty, the record's files otherwise untouched"
    before == [nil, nil]
    first.is_a?(Time)
    dated_back < first
    second > dated_back
    record.wake_path == record.dir / "wake"
    record.wake_path.size.zero?
    record.status == Dev::Plan::BuildRecord::Status::Running
    record.dir.children.map { |path| path.basename.to_s }.sort == ["driver.json", "stream.ndjson", "wake"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "wake refuses a record whose directory is gone with the system's error; woken_at over it is nothing (dev#1281)" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver)
    FileUtils.rm_rf(record.dir)

    When
    error = assert_raises(Errno::ENOENT) { record.wake }

    Then
    error.message.include?(record.wake_path.to_s)
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "driver.json says whether the driver is attended: written as the facts had it, read back by a watcher; a record from before the field reads as unattended (dev#1232)" do
    Given "an attended driver's record, and a record written before `attended` was a fact"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    attended = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.utc(2026, 12, 23, 15),
      checkout: Pathname("/src/demo"), attended: true,
    )
    older = Pathname(dir) / "older"
    older.mkpath
    (older / "driver.json").write('{"ref":"d3mlabs/demo#1","pid":1,"command":"c","started_at":"2026-12-23T15:00:00Z","checkout":"/c"}')
    (older / "stream.ndjson").write("")

    When
    created = records.create(id: ID, driver: attended)

    Then
    JSON.parse((created.dir / "driver.json").read).fetch("attended") == true
    Dev::Plan::BuildRecord.open(created.dir).driver.attended == true
    Dev::Plan::BuildRecord.open(older).driver.attended == false

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "driver.json says whether the build is a `--reach` one, and the driver's pulled plan files are its checkout's `.cursor/plans/`; a record from before the field reads as a subtree's (dev#1280)" do
    Given "a `--reach` driver's record, and a record written before `reach` was a fact"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    reaching = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local --reach", started_at: Time.utc(2026, 12, 23, 15),
      checkout: Pathname("/src/demo"), reach: true,
    )
    older = Pathname(dir) / "older"
    older.mkpath
    (older / "driver.json").write('{"ref":"d3mlabs/demo#1","pid":1,"command":"c","started_at":"2026-12-23T15:00:00Z","checkout":"/c"}')
    (older / "stream.ndjson").write("")

    When
    created = records.create(id: ID, driver: reaching)

    Then
    JSON.parse((created.dir / "driver.json").read).fetch("reach") == true
    Dev::Plan::BuildRecord.open(created.dir).driver.reach == true
    Dev::Plan::BuildRecord.open(created.dir).driver.plans_dir == Pathname("/src/demo/.cursor/plans")
    Dev::Plan::BuildRecord.open(older).driver.reach == false
    Dev::Plan::BuildRecord.open(older).driver.plans_dir == Pathname("/c/.cursor/plans")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "driver.json says whether the driver is local: written as the facts had it, read back; a record from before the field reads it off its command — #{label} (dev#1334)" do
    Given "a local driver's record, and a record written before `local` was a fact"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    local = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.utc(2026, 12, 23, 15),
      checkout: Pathname("/src/demo"), local: true,
    )
    older = Pathname(dir) / "older"
    older.mkpath
    (older / "driver.json").write(JSON.generate("ref" => "d3mlabs/demo#1", "pid" => 1, "command" => command, "started_at" => "2026-12-23T15:00:00Z", "checkout" => "/c"))
    (older / "stream.ndjson").write("")

    When
    created = records.create(id: ID, driver: local)

    Then
    JSON.parse((created.dir / "driver.json").read).fetch("local") == true
    Dev::Plan::BuildRecord.open(created.dir).driver.local == true
    Dev::Plan::BuildRecord.open(older).driver.local == older_local

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                            | command                                  | older_local
    "`--local` in the command"       | "dev plan build d3mlabs/demo#1 --local"  | true
    "`dev plan open … --local`"      | "dev plan open d3mlabs/demo#1 --local"   | true
    "`--watch`: a dispatched driver" | "dev plan build d3mlabs/demo#1 --watch"  | false
    "a bare command"                 | "c"                                      | false
  end

  # dev#1338: the rework rule the driver derives by is the record's, so a
  # board over it derives the same verdict; a record from before the
  # field, or a dispatched driver's, carries none.
  test "driver.json keeps the driver's rework rule — cap and identity — read back as the rule; a record without one reads none" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    rule = Dev::Plan::ReworkRule.new(cap: 2, identity: "JPDuchesne")
    local = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.utc(2026, 12, 23, 15),
      checkout: Pathname("/src/demo"), local: true, rework: rule,
    )
    older = Pathname(dir) / "older"
    older.mkpath
    (older / "driver.json").write(JSON.generate("ref" => "d3mlabs/demo#1", "pid" => 1, "command" => "c", "started_at" => "2026-12-23T15:00:00Z", "checkout" => "/c"))
    (older / "stream.ndjson").write("")

    When
    created = records.create(id: ID, driver: local)

    Then
    JSON.parse((created.dir / "driver.json").read).fetch("rework") == { "cap" => 2, "identity" => "JPDuchesne" }
    Dev::Plan::BuildRecord.open(created.dir).driver.rework == rule
    Dev::Plan::BuildRecord.open(older).driver.rework.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1296): the identity the driver
  # drives as is the record's, so the board's `b` claims for it; a record
  # from before the field carries none, and `b` over it claims nothing.
  test "driver.json keeps the driver's identity as its login, read back as the identity; a record without one reads none" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    identity = Dev::Plan::DriverIdentity.new(login: "JPDuchesne")
    local = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("demo#1"), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.utc(2026, 12, 23, 15),
      checkout: Pathname("/src/demo"), local: true, identity: identity,
    )
    older = Pathname(dir) / "older"
    older.mkpath
    (older / "driver.json").write(JSON.generate("ref" => "d3mlabs/demo#1", "pid" => 1, "command" => "c", "started_at" => "2026-12-23T15:00:00Z", "checkout" => "/c"))
    (older / "stream.ndjson").write("")

    When
    created = records.create(id: ID, driver: local)

    Then
    JSON.parse((created.dir / "driver.json").read).fetch("identity") == "JPDuchesne"
    Dev::Plan::BuildRecord.open(created.dir).driver.identity == identity
    Dev::Plan::BuildRecord.open(older).driver.identity.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a driver.json whose rework rule is not one — a cap of none — is MissingDriverError, not a raise of the rule's" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Pathname(dir) / ID
    record.mkpath
    (record / "driver.json").write(JSON.generate(
      "ref" => "d3mlabs/demo#1", "pid" => 1, "command" => "c", "started_at" => "2026-12-23T15:00:00Z", "checkout" => "/c",
      "rework" => { "cap" => 0, "identity" => "JPDuchesne" },
    ))
    (record / "stream.ndjson").write("")

    Expect
    assert_raises(Dev::Plan::BuildRecord::MissingDriverError) { Dev::Plan::BuildRecord.open(record) }.message.include?("count of passes")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rework request is the `rework/<node number>` file (dev#1334): absent until asked — a record from before the requests has none — present and empty once asked, read by another process, gone once cleared, clearing twice harmless; the status is running throughout" do
    Given "a record of this process, and the same record opened as a driver would"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    record = records.create(id: ID, driver: driver)
    reader = Dev::Plan::BuildRecord.open(record.dir)

    When
    before = [record.rework_requested?(ref("demo#10")), reader.rework_requested?(ref("demo#10"))]
    record.request_rework(ref("demo#10"))
    while_asked = [record.rework_requested?(ref("demo#10")), reader.rework_requested?(ref("demo#10")), reader.rework_requested?(ref("demo#11"))]
    record.clear_rework(ref("demo#10"))
    record.clear_rework(ref("demo#10"))

    Then "one file per node asked, under `rework/`, empty; the other node's absent; the record's files otherwise untouched"
    before == [false, false]
    while_asked == [true, true, false]
    record.rework_path(ref("demo#10")) == record.dir / "rework" / "10"
    !record.rework_requested?(ref("demo#10"))
    !reader.rework_requested?(ref("demo#10"))
    record.status == Dev::Plan::BuildRecord::Status::Running
    record.dir.children.map { |path| path.basename.to_s }.sort == ["driver.json", "rework", "stream.ndjson"]
    (record.dir / "rework").children.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rework request's file is empty, and a request asked twice is one file (dev#1334)" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver)

    When
    record.request_rework(ref("demo#10"))
    record.request_rework(ref("demo#10"))

    Then
    (record.dir / "rework").children.map { |path| path.basename.to_s } == ["10"]
    record.rework_path(ref("demo#10")).size.zero?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # Every file of the record, and the directory, dated `at`: a record whose last write was then.
  def age(record, at:)
    File.utime(at, at, *record.dir.children.map(&:to_s), record.dir.to_s)
  end

  test "last_write_at is the newest mtime among the record's files, whatever started_at says; the directory's own when it holds none" do
    Given "a record started a month ago by its facts, its stream written a day ago and a pass's log written now"
    dir = Dir.mktmpdir("dev-plan-record-")
    now = Time.now
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver(started_at: now - 30 * 86_400))
    age(record, at: now - 86_400)
    record.log_path(10).write("pass of demo#10 begins\n")
    bare = Pathname(dir) / "bare"
    FileUtils.mkdir_p(bare)
    File.utime(now - 3600, now - 3600, bare.to_s)

    Expect
    (record.last_write_at - record.log_path(10).mtime).abs < 1
    record.last_write_at > now - 60
    (Dev::Plan::BuildRecord.new(dir: bare, driver: driver).last_write_at - (now - 3600)).abs < 1

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stale? and prune: #{label} (dev#1196)" do
    Given "a record of that status whose last write is that old, beside a young running one"
    dir = Dir.mktmpdir("dev-plan-record-")
    now = Time.utc(2026, 12, 31, 12)
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    record = records.create(id: ID, driver: driver(pid: alive ? Process.pid : dead_pid))
    record.append(tally_event(built: ["demo#10"])) if tally
    age(record, at: now - age_seconds)
    young = records.create(id: "20261223T110000Z-0002", driver: driver)
    age(young, at: now - 60)

    When
    stale = record.stale?(ttl: Dev::CacheTtl::DEFAULT, now: now)
    pruned = records.prune(ttl: Dev::CacheTtl::DEFAULT, now: now)

    Then "the verdict is the same one both ways; what prune answers is what is gone, and the young record stands"
    stale == removed
    pruned.map(&:id) == (removed ? [ID] : [])
    record.dir.exist? == !removed
    young.dir.directory?
    records.all.map(&:id) == (removed ? [young.id] : [young.id, ID])

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                          | tally | alive | age_seconds         | removed
    "a finished record older than the TTL goes"    | true  | true  | 7 * 86_400 + 1      | true
    "an abandoned record older than the TTL goes"  | false | false | 7 * 86_400 + 1      | true
    "a finished record within the TTL stays"       | true  | true  | 7 * 86_400 - 1      | false
    "an abandoned record within the TTL stays"     | false | false | 3600                | false
    "a running record stays whatever its age"      | false | true  | 400 * 86_400        | false
  end

  test "prune over no records dir removes nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")

    Expect
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "absent").prune(ttl: Dev::CacheTtl::DEFAULT, now: Time.now) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "all lists the records newest first, a directory without a readable driver.json passed over; record finds by id, newest by ref" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    older = records.create(id: "20261223T090000Z-0001", driver: driver(started_at: Time.utc(2026, 12, 23, 9)))
    newer = records.create(id: "20261223T110000Z-0002", driver: driver(started_at: Time.utc(2026, 12, 23, 11)))
    other = records.create(id: "20261223T100000Z-0003", driver: driver(started_at: Time.utc(2026, 12, 23, 10), ref: ref("demo#2")))
    FileUtils.mkdir_p(Pathname(dir) / "stray")
    FileUtils.mkdir_p(Pathname(dir) / "broken")
    (Pathname(dir) / "broken" / "driver.json").write("not json")

    Expect
    records.all.map(&:id) == [newer.id, other.id, older.id]
    records.record(older.id).driver.to_h == older.driver.to_h
    records.record("20261223T000000Z-ffff").nil?
    records.newest(ref("demo#1")).id == newer.id
    records.newest(ref("demo#9")).nil?
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "absent").all == []
    Dev::Plan::BuildRecords.id?("20261223T110000Z-0002")
    !Dev::Plan::BuildRecords.id?("demo#1")
    !Dev::Plan::BuildRecords.id?("104")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A run record as the executor writes one: in flight when `outcome` is nil, else ended.
  def run_record(text, dispatch_id:, outcome:, at:, pid: 4242)
    node = ref(text)
    Dev::Plan::BuildRecord::RunRecord.new(
      ref: node, dispatch_id: dispatch_id, status: outcome ? Dev::Plan::Run::Status::Completed : Dev::Plan::Run::Status::InProgress,
      outcome: outcome, exit_status: outcome && 1, pid: pid, dispatched_at: at, ended_at: outcome && at + 60,
      worktree: outcome && Pathname("/src/demo/.git/dev/worktrees/#{node.number}"), log: Pathname("/builds/#{ID}/#{node.number}.log"),
    )
  end

  test "write_run lands <n>.json whole — nothing staged beside it — as the dev-plan-run/1 schema; runs reads each back, and its Run is the executor's (dev#1179)" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver)
    in_flight = Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref("demo#10"), dispatch_id: "20261223T100100Z-1111", status: Dev::Plan::Run::Status::Queued, outcome: nil, exit_status: nil,
      pid: nil, dispatched_at: Time.utc(2026, 12, 23, 15, 1), ended_at: nil, worktree: nil, log: nil,
    )
    ended = run_record("demo#11", dispatch_id: "20261223T100200Z-2222", outcome: Dev::Plan::Run::Outcome::Failure, at: Time.utc(2026, 12, 23, 15, 2))

    When
    record.write_run(in_flight)
    record.write_run(ended)
    reread = Dev::Plan::BuildRecord.open(record.dir).runs.sort_by(&:dispatched_at)

    Then
    record.dir.children.map { |child| child.basename.to_s }.sort == ["10.json", "11.json", "driver.json", "stream.ndjson"]
    record.run_path(11) == record.dir / "11.json"
    JSON.parse((record.dir / "11.json").read) == {
      "schema" => "dev-plan-run/1", "ref" => "#{REPO}#11", "dispatch_id" => "20261223T100200Z-2222", "status" => "completed",
      "outcome" => "failure", "exit_status" => 1, "pid" => 4242, "dispatched_at" => "2026-12-23T15:02:00Z", "ended_at" => "2026-12-23T15:03:00Z",
      "worktree" => "/src/demo/.git/dev/worktrees/11", "log" => "/builds/#{ID}/11.log",
    }
    JSON.parse((record.dir / "10.json").read).values_at("status", "outcome", "exit_status", "pid", "ended_at", "worktree", "log") == ["queued", nil, nil, nil, nil, nil, nil]
    reread.map(&:to_h) == [in_flight.to_h, ended.to_h]
    reread.map(&:completed?) == [false, true]
    reread.fetch(1).run == Dev::Plan::Run.new(
      status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Failure, url: "local:20261223T100200Z-2222",
      worktree: Pathname("/src/demo/.git/dev/worktrees/11"), log: Pathname("/builds/#{ID}/11.log"), exit_status: 1,
    )
    reread.fetch(1).run.exited?
    reread.fetch(0).run == Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Queued, outcome: nil, url: "local:20261223T100100Z-1111")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "remove_run takes a pass's record back; a record with no run records, or none at all, has none" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver)
    record.write_run(run_record("demo#10", dispatch_id: "20261223T100100Z-1111", outcome: nil, at: Time.utc(2026, 12, 23, 15, 1)))
    FileUtils.rm_rf(Pathname(dir) / "gone")

    When
    record.remove_run(ref("demo#10"))
    record.remove_run(ref("demo#12"))

    Then
    record.runs == []
    Dev::Plan::BuildRecord.new(dir: Pathname(dir) / "gone", driver: driver).runs == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "runs refuses a <n>.json of another shape (#{label}) with the typed error" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    record = Dev::Plan::BuildRecords.new(root: Pathname(dir)).create(id: ID, driver: driver)
    (record.dir / "10.json").write(text)

    When
    record.runs

    Then
    raises(Dev::Plan::BuildRecord::MalformedRunError)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label               | text
    "not JSON"          | "{"
    "another schema"    | '{"schema":"dev-plan-run/9","ref":"d3mlabs/demo#10","dispatch_id":"x","status":"queued","outcome":null,"exit_status":null,"pid":null,"dispatched_at":"2026-12-23T15:00:00Z","ended_at":null,"worktree":null,"log":null}'
    "a field missing"   | '{"schema":"dev-plan-run/1","ref":"d3mlabs/demo#10"}'
    "an unknown status" | '{"schema":"dev-plan-run/1","ref":"d3mlabs/demo#10","dispatch_id":"x","status":"paused","outcome":null,"exit_status":null,"pid":null,"dispatched_at":"2026-12-23T15:00:00Z","ended_at":null,"worktree":null,"log":null}'
    "not an object"     | "[]"
  end

  test "latest_runs answers each ref from the newest dispatched run record of any build on the machine; an in-flight record of a dead driver is abandoned — told to the block, the next newest standing in; a ref with none has no entry" do
    Given "three builds: an old finished one, a live one, and one whose driver is gone mid-pass"
    dir = Dir.mktmpdir("dev-plan-record-")
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir))
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    old = records.create(id: "20261223T080000Z-0001", driver: driver(started_at: Time.utc(2026, 12, 23, 8)))
    live = records.create(id: "20261223T090000Z-0002", driver: driver(started_at: Time.utc(2026, 12, 23, 9), ref: ref("demo#2")))
    dead = records.create(id: "20261223T100000Z-0003", driver: driver(started_at: Time.utc(2026, 12, 23, 10), pid: dead_pid))
    old.write_run(run_record("demo#10", dispatch_id: "20261223T080100Z-aaaa", outcome: Dev::Plan::Run::Outcome::Success, at: Time.utc(2026, 12, 23, 8, 1)))
    old.write_run(run_record("demo#11", dispatch_id: "20261223T080200Z-bbbb", outcome: Dev::Plan::Run::Outcome::Failure, at: Time.utc(2026, 12, 23, 8, 2)))
    live.write_run(run_record("demo#10", dispatch_id: "20261223T090100Z-cccc", outcome: Dev::Plan::Run::Outcome::Failure, at: Time.utc(2026, 12, 23, 9, 1)))
    live.write_run(run_record("demo#12", dispatch_id: "20261223T090200Z-dddd", outcome: nil, at: Time.utc(2026, 12, 23, 9, 2)))
    dead.write_run(run_record("demo#11", dispatch_id: "20261223T100100Z-eeee", outcome: nil, at: Time.utc(2026, 12, 23, 10, 1)))
    dead.write_run(run_record("demo#13", dispatch_id: "20261223T100200Z-ffff", outcome: Dev::Plan::Run::Outcome::Busy, at: Time.utc(2026, 12, 23, 10, 2)))
    abandoned = []

    When
    latest = records.latest_runs(%w[demo#10 demo#11 demo#12 demo#13 demo#14].map { |text| ref(text) }) { |node, record| abandoned << [node, record.id] }

    Then "10: the live build's failure over the old success; 11: the dead build's in-flight record abandoned, the old failure stands; 12: running under the live driver; 13: the dead driver did end it; 14: nothing"
    latest.transform_values(&:url) == {
      ref("demo#10") => "local:20261223T090100Z-cccc", ref("demo#11") => "local:20261223T080200Z-bbbb",
      ref("demo#12") => "local:20261223T090200Z-dddd", ref("demo#13") => "local:20261223T100200Z-ffff",
    }
    latest.fetch(ref("demo#10")).outcome == Dev::Plan::Run::Outcome::Failure
    latest.fetch(ref("demo#12")).status == Dev::Plan::Run::Status::InProgress
    latest.fetch(ref("demo#13")).outcome == Dev::Plan::Run::Outcome::Busy
    abandoned == [[ref("demo#11"), dead.id]]
    dead.abandoned_notice(ref("demo#11"), from: REPO) ==
      "{{!}} demo#11: its pass under #{dead.dir} was abandoned — the driver of build 20261223T100000Z-0003 (pid #{dead_pid}) is gone before it ended; no run read from it"
    dead.abandoned_notice(ref("demo#11")).start_with?("{{!}} #{REPO}#11: ")
    records.latest_runs([ref("demo#11")]) == { ref("demo#11") => latest.fetch(ref("demo#11")) }
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "absent").latest_runs([ref("demo#10")]) == {}

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open refuses a directory that is no record (#{label}) with the typed error" do
    Given
    dir = Dir.mktmpdir("dev-plan-record-")
    setup.call(Pathname(dir))

    When
    Dev::Plan::BuildRecord.open(Pathname(dir))

    Then
    raises(Dev::Plan::BuildRecord::MissingDriverError)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label              | setup
    "no driver.json"   | ->(_dir) { nil }
    "not JSON"         | ->(dir) { (dir / "driver.json").write("{") }
    "a field missing"  | ->(dir) { (dir / "driver.json").write('{"ref":"d3mlabs/demo#1"}') }
    "a malformed ref"  | ->(dir) { (dir / "driver.json").write('{"ref":"x","pid":1,"command":"c","started_at":"2026-12-23T15:00:00Z","checkout":"/c"}') }
  end
end

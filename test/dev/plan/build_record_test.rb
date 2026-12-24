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
    Dev::Plan::InProcessExecutor.default_locks_dir(env: { "XDG_STATE_HOME" => "/var/tmp/state" }) == Pathname("/var/tmp/state/dev/plan-locks")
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
      "started_at" => "2026-12-23T15:00:00Z", "checkout" => "/src/demo",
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

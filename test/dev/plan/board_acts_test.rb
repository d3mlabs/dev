# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/fake_label_store"

# The one service behind `dev plan hold`/`resume` and the board's keys
# (dev#1278; plans#135): each act a write, a readback and the verdict
# the readback gives, over the fake label store and a build record in a
# temp dir. The readback is judged from what the store answers after
# the write — a store whose writes change nothing is refused, whatever
# the write asked.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardActsTest < Minitest::Test
  Acts = Dev::Plan::BoardActs
  HELD = Dev::Plan::ResumableMark::HELD
  FAILED = Dev::Plan::ResumableMark::FAILED
  REPO = "d3mlabs/demo"
  PLANS = "d3mlabs/plans"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO, default_org: "d3mlabs")
  end

  # A driver's record under a temp dir: the flag's file is the record's.
  def record_in(dir)
    driver = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("plans#1"), pid: Process.pid, command: "dev plan open #{PLANS}#1", started_at: Time.now, checkout: Pathname(dir),
    )
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds").create(id: "20261230T100000Z-0001", driver: driver)
  end

  test "Acted and Refused are values: equal by act, ref and what the readback said" do
    Expect
    assert_value_semantics(
      Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true),
      equal_to: Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true),
      unequal_to: [
        Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: false),
        Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: true, lifted: [HELD]),
        Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#11"), written: true),
      ],
    )
    assert_value_semantics(
      Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "does not carry `held` after the write"),
      equal_to: Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "does not carry `held` after the write"),
      unequal_to: [
        Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "could not be held — HTTP 403"),
        Acts::Refused.new(act: Acts::Act::Resume, ref: ref("demo#10"), reason: "does not carry `held` after the write"),
      ],
    )
  end

  test "hold puts `held` on an issue and reads it back; one already held has nothing written and says so" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "ai")
    acts = Acts.new(issues: issues)

    When
    first = acts.hold(ref("demo#10"))
    again = acts.hold(ref("demo#10"))

    Then "one write; the readback is the store's labels after it"
    issues.writes == [[:add, "#{REPO}#10", ["held"]]]
    issues.labels(ref("demo#10")) == ["ai", "held"]
    first == Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true)
    again == Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: false)
    first.line == "held #{REPO}#10"
    first.line(from: REPO) == "held demo#10"
    again.line(from: REPO) == "demo#10 is already held"
  end

  test "resume lifts #{label}, `held` first, and names what it lifted; an issue carrying neither has nothing written" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    acts = Acts.new(issues: issues)

    When
    result = acts.resume(ref("demo#10"))

    Then
    result == Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: !removed.empty?, lifted: marks)
    issues.writes == removed.map { |name| [:remove, "#{REPO}#10", name] }
    issues.labels(ref("demo#10")) == left
    result.line(from: REPO) == line

    Where
    label      | carried            | removed            | marks          | left   | line
    "`held`"   | ["held", "ai"]     | ["held"]           | [HELD]         | ["ai"] | "resumed demo#10 — lifted held"
    "`failed`" | ["failed"]         | ["failed"]         | [FAILED]       | []     | "resumed demo#10 — cleared failed"
    "both"     | ["failed", "held"] | ["held", "failed"] | [HELD, FAILED] | []     | "resumed demo#10 — lifted held and cleared failed"
    "neither"  | ["ai"]             | []                 | []             | ["ai"] | "demo#10 is neither held nor failed"
  end

  test "a label write whose readback disagrees is refused by what the store answers, never by what was asked: #{label}" do
    Given "a store whose writes change nothing"
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried).stick!
    acts = Acts.new(issues: issues)

    When
    result = acts.public_send(act, ref("demo#10"))

    Then "the write was made, and the verdict reads the labels after it"
    issues.writes.size == 1
    result == Acts::Refused.new(act: kind, ref: ref("demo#10"), reason: reason)
    result.line == "#{REPO}#10 #{reason}"
    result.line(from: REPO) == "demo#10 #{reason}"

    Where
    label          | act     | carried    | kind                | reason
    "the hold"     | :hold   | []         | Acts::Act::Hold     | "does not carry `held` after the write"
    "the `held`"   | :resume | ["held"]   | Acts::Act::Resume   | "still carries `held` after the write"
    "the `failed`" | :resume | ["failed"] | Acts::Act::Resume   | "still carries `failed` after the write"
  end

  test "a resume whose first mark sticks stops there: the marks after it are not written" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held", "failed").stick!
    acts = Acts.new(issues: issues)

    When
    result = acts.resume(ref("demo#10"))

    Then
    result.is_a?(Acts::Refused)
    issues.writes == [[:remove, "#{REPO}#10", "held"]]
  end

  test "a write the store refuses is a Refused with the store's words, never a raise: #{label}" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried).refuse!
    acts = Acts.new(issues: issues)

    When
    result = acts.public_send(act, ref("demo#10"))

    Then
    result == Acts::Refused.new(act: kind, ref: ref("demo#10"), reason: "#{not_done} — gh api repos/#{REPO}/issues/10/labels failed (#{method}): HTTP 403")
    result.line(from: REPO) == "demo#10 #{not_done} — gh api repos/#{REPO}/issues/10/labels failed (#{method}): HTTP 403"

    Where
    label        | act     | carried  | kind              | not_done               | method
    "the hold"   | :hold   | []       | Acts::Act::Hold   | "could not be held"    | "POST"
    "the resume" | :resume | ["held"] | Acts::Act::Resume | "could not be resumed" | "DELETE"
  end

  test "pause sets the record's flag and reads it back; drive lifts it and reads it back" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    acts = Acts.new(issues: FakeLabelStore.new)

    When
    paused = acts.pause(record)
    paused_flag = record.paused?
    driving = acts.drive(record)

    Then
    paused == Acts::Acted.new(act: Acts::Act::Pause, ref: ref("plans#1"), written: true)
    paused_flag
    driving == Acts::Acted.new(act: Acts::Act::Drive, ref: ref("plans#1"), written: true)
    !record.paused?
    paused.line(from: PLANS) == "paused the driver of plans#1"
    driving.line == "set the driver of #{PLANS}#1 driving"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pause the system refuses — the record's directory gone — is a Refused with the system's words" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    FileUtils.rm_rf(record.paused_path.dirname)
    acts = Acts.new(issues: FakeLabelStore.new)

    When
    result = acts.pause(record)

    Then
    result.is_a?(Acts::Refused)
    result.act == Acts::Act::Pause
    result.ref == ref("plans#1")
    result.line(from: PLANS).start_with?("the driver of plans#1 could not be paused — No such file or directory")
    !record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a drive whose readback still finds the flag — one the removal could not take — is refused by the readback" do
    Given "a flag that is a directory: the removal leaves it, and the record still reads paused"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    record.paused_path.mkpath
    acts = Acts.new(issues: FakeLabelStore.new)

    When
    result = acts.drive(record)

    Then
    result == Acts::Refused.new(act: Acts::Act::Drive, ref: ref("plans#1"), reason: "is still paused after the write")
    result.line(from: PLANS) == "the driver of plans#1 is still paused after the write"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

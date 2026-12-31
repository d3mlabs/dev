# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "support/fake_gh"
require "tmpdir"

# The forge's side of a dispatch over a scripted gh: what dev asks, in
# which words, and how each answer is read.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::WorkflowRunsTest < Minitest::Test
  QUEUED = { "databaseId" => 42, "url" => "https://github.com/o/r/actions/runs/42", "status" => "queued", "conclusion" => nil }.freeze
  GREEN = QUEUED.merge("status" => "completed", "conclusion" => "success").freeze
  RUN = Dev::Lifecycle::WorkflowRun.new(id: 42, url: "https://github.com/o/r/actions/runs/42", status: "queued", conclusion: nil)

  def setup
    @gh = FakeGh.new
    @slept = []
    @runs = Dev::Lifecycle::WorkflowRuns.new(gh: @gh, sleeper: ->(seconds) { @slept << seconds })
  end

  def branch
    Dev::Lifecycle::SnapshotBranch.mint(runner: "box", now: Time.utc(2026, 11, 6, 10, 0, 0), nonce: "abcdef")
  end

  test "dispatch runs the workflow by file on the ref with each input as -f name=value" do
    Given
    @gh.answers(["workflow", "run"], with: "")

    When
    @runs.dispatch(workflow: "dev-lifecycle.yml", ref: branch.name, inputs: { "verbs" => "build x", "runner" => "box", "fetch" => "false" })

    Then
    @gh.calls.map(&:argv) == [
      ["workflow", "run", "dev-lifecycle.yml", "--ref", branch.name, "-f", "verbs=build x", "-f", "runner=box", "-f", "fetch=false"],
    ]
  end

  test "a dispatch with no ref runs the workflow on the repo's default branch, in the repo named (dev#1106)" do
    Given
    @gh.answers(["workflow", "run"], with: "")

    When
    @runs.dispatch(workflow: "dev-plan.yml", repo: "d3mlabs/x", inputs: { "plan" => "d3mlabs/plans#9" })

    Then
    @gh.calls.map(&:argv) == [["workflow", "run", "dev-plan.yml", "-R", "d3mlabs/x", "-f", "plan=d3mlabs/plans#9"]]
  end

  test "carries? asks the forge for the workflow by file in the repo: #{what}" do
    Given
    found ? @gh.answers(["api"], with: { "id" => 7, "path" => ".github/workflows/dev-plan.yml" }) : @gh.refuses(["api"], with: "gh: Not Found (HTTP 404)")

    When
    carries = @runs.carries?(workflow: "dev-plan.yml", repo: "d3mlabs/x")

    Then
    carries == found
    @gh.calls.map(&:argv) == [["api", "repos/d3mlabs/x/actions/workflows/dev-plan.yml"]]

    Where
    what                                   | found
    "the repo carries it"                  | true
    "no such workflow, or no access (404)" | false
  end

  test "a carries? the forge refuses for another reason raises as gh's complaint" do
    Given
    @gh.refuses(["api"], with: "gh: rate limit exceeded (HTTP 403)")

    When
    @runs.carries?(workflow: "dev-plan.yml", repo: "d3mlabs/x")

    Then
    raises Dev::Lifecycle::Gh::CommandFailedError
  end

  test "locate_by_name lists the workflow's recent dispatches in the repo and reads the run whose name is the one asked for" do
    Given "an older run of the same name beneath the newest, and another plan's run above it"
    named = QUEUED.merge("displayTitle" => "plan build-node d3mlabs/plans#9 d3mlabs/x#1 k7f2")
    other = QUEUED.merge("databaseId" => 43, "displayTitle" => "plan build d3mlabs/plans#8 a1b2")
    older = named.merge("databaseId" => 41, "status" => "completed", "conclusion" => "success")
    @gh.answers(["run", "list"], with: [other, named, older])

    When
    run = @runs.locate_by_name(workflow: "dev-plan.yml", name: "plan build-node d3mlabs/plans#9 d3mlabs/x#1 k7f2", repo: "d3mlabs/x")

    Then
    run == RUN
    @gh.calls.first.argv == [
      "run", "list", "--workflow", "dev-plan.yml", "-R", "d3mlabs/x", "--event", "workflow_dispatch", "--limit", "20",
      "--json", "databaseId,url,status,conclusion,createdAt,updatedAt,displayTitle",
    ]
  end

  test "locate_by_name polls while the listing lags the dispatch, and a run never listed is RunNotListedError naming the run" do
    Given
    @gh.answers(["run", "list"], with: []).answers(["run", "list"], with: [QUEUED.merge("displayTitle" => "another")])
    (Dev::Lifecycle::WorkflowRuns::LOCATE_ATTEMPTS - 2).times { @gh.answers(["run", "list"], with: []) }

    When
    @runs.locate_by_name(workflow: "dev-plan.yml", name: "plan build d3mlabs/plans#9 k7f2")

    Then
    error = raises(Dev::Lifecycle::WorkflowRuns::RunNotListedError)
    error.message == "GitHub listed no run of dev-plan.yml named \"plan build d3mlabs/plans#9 k7f2\" within 60s of the dispatch — " \
      "look at the workflow's Actions page"
    @slept.size == Dev::Lifecycle::WorkflowRuns::LOCATE_ATTEMPTS - 1
  end

  test "locate lists the one workflow_dispatch run on the snapshot branch and reads it as a run" do
    Given
    @gh.answers(["run", "list"], with: [QUEUED])

    When
    run = @runs.locate(workflow: "dev-lifecycle.yml", branch:)

    Then
    run == RUN
    @gh.calls.first.argv == [
      "run", "list", "--workflow", "dev-lifecycle.yml", "--branch", branch.name, "--event", "workflow_dispatch", "--limit", "1",
      "--json", "databaseId,url,status,conclusion,createdAt,updatedAt",
    ]
    @slept == []
  end

  test "locate polls while the forge has not listed the run yet, sleeping the interval between attempts" do
    Given "two empty answers before the run appears"
    @gh.answers(["run", "list"], with: []).answers(["run", "list"], with: []).answers(["run", "list"], with: [QUEUED])

    When
    run = @runs.locate(workflow: "dev-lifecycle.yml", branch:)

    Then
    run == RUN
    @gh.calls.size == 3
    @slept == [2, 2]
  end

  test "a run never listed is RunNotListedError after the attempts, naming the workflow, the branch and the window" do
    Given
    Dev::Lifecycle::WorkflowRuns::LOCATE_ATTEMPTS.times { @gh.answers(["run", "list"], with: []) }

    When
    @runs.locate(workflow: "dev-lifecycle.yml", branch:)

    Then
    error = raises(Dev::Lifecycle::WorkflowRuns::RunNotListedError)
    error.message == "GitHub listed no run of dev-lifecycle.yml on #{branch} within 60s of the dispatch — look at the workflow's Actions page"
    @slept.size == Dev::Lifecycle::WorkflowRuns::LOCATE_ATTEMPTS - 1
  end

  test "watch streams `gh run watch` to the terminal, then reads the verdict back" do
    Given
    @gh.answers(["run", "watch"], with: "").answers(["run", "view"], with: GREEN)

    When
    finished = @runs.watch(RUN)

    Then
    finished.succeeded?
    @gh.calls.map(&:argv) == [["run", "watch", "42"], ["run", "view", "42", "--json", "databaseId,url,status,conclusion,createdAt,updatedAt"]]
  end

  test "a watch gh drops is WatchLostError naming the run's page; the verdict is not read" do
    Given
    @gh.refuses(["run", "watch"], with: "connection reset")

    When
    @runs.watch(RUN)

    Then
    error = raises(Dev::Lifecycle::WorkflowRuns::WatchLostError)
    error.message.start_with?("lost the watch on https://github.com/o/r/actions/runs/42 (")
    error.message.end_with?("); the run continues on GitHub")
    @gh.calls.size == 1
  end

  test "download creates the directory and lands the named artifact's files in it" do
    Given
    dir = Pathname(Dir.mktmpdir("workflow-runs-"))
    into = dir / "store" / "rspock"
    @gh.carries(42, "rspock", "rspock.zip" => "zip", "build-id.json" => "{}")

    When
    @runs.download(RUN, name: "rspock", into:)

    Then "gh is asked for the artifact by name; the files are in the directory and nothing else is left in the store"
    @gh.calls.first.argv.first(5) == ["run", "download", "42", "--name", "rspock"]
    (into / "rspock.zip").read == "zip"
    (into / "build-id.json").read == "{}"
    (dir / "store").children == [into]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "download replaces the artifact the directory already holds: a second fetch of a build lands over the first" do
    Given "a previous artifact of the build in the store, and a stage beside it"
    dir = Pathname(Dir.mktmpdir("workflow-runs-"))
    into = (dir / "store" / "rspock").tap(&:mkpath)
    (into / "rspock.zip").write("old")
    (into / "build-id.json").write("old")
    (into / "stage").mkpath
    @gh.carries(42, "rspock", "rspock.zip" => "new", "build-id.json" => "new")

    When
    @runs.download(RUN, name: "rspock", into:)

    Then "the fetched files stand where the old ones were; the stage is untouched; the store holds no scratch"
    (into / "rspock.zip").read == "new"
    (into / "build-id.json").read == "new"
    (into / "stage").directory?
    (dir / "store").children == [into]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a download gh refuses leaves the directory as it was and no scratch behind" do
    Given
    dir = Pathname(Dir.mktmpdir("workflow-runs-"))
    into = (dir / "store" / "rspock").tap(&:mkpath)
    (into / "rspock.zip").write("old")
    @gh.refuses(["run", "download"], with: "no valid artifacts found to download")

    When
    @runs.download(RUN, name: "rspock", into:)

    Then
    raises Dev::Lifecycle::Gh::CommandFailedError
    (into / "rspock.zip").read == "old"
    (dir / "store").children == [into]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an answer that is not JSON is MalformedRunError: #{what}" do
    Given
    @gh.answers(prefix, with: "<html>rate limited</html>")

    When
    call.call(@runs)

    Then
    raises Dev::Lifecycle::WorkflowRuns::MalformedRunError

    Where
    what     | prefix          | call
    "list"   | ["run", "list"] | ->(runs) { runs.locate(workflow: "dev-lifecycle.yml", branch: Dev::Lifecycle::SnapshotBranch.mint(runner: "box")) }
    "view"   | ["run", "view"] | ->(runs) { runs.view(RUN) }
  end

  test "a listed record that is not a run object is MalformedRunError" do
    Given
    @gh.answers(["run", "list"], with: [42])

    When
    @runs.locate(workflow: "dev-lifecycle.yml", branch:)

    Then
    error = raises(Dev::Lifecycle::WorkflowRuns::MalformedRunError)
    error.message == "gh answered with 42, not a run"
  end

  test "a run object dev cannot read is MalformedRunError naming the record: #{what}" do
    Given
    @gh.answers(["run", "view"], with: record)

    When
    @runs.view(RUN)

    Then
    error = raises(Dev::Lifecycle::WorkflowRuns::MalformedRunError)
    error.message.start_with?("gh answered with a run dev cannot read (")
    error.message.end_with?(": #{record.inspect}")

    Where
    what                  | record
    "a field missing"     | QUEUED.except("url")
    "an id not a number"  | QUEUED.merge("databaseId" => "forty-two")
  end

  test "a conclusion the forge leaves empty reads as none" do
    Given
    @gh.answers(["run", "view"], with: QUEUED.merge("conclusion" => ""))

    Expect
    @runs.view(RUN).conclusion.nil?
  end

  test "view reads the run in the repo named, with when the forge created and last updated it; an instant the forge leaves out reads as none" do
    Given
    @gh.answers(["run", "view"], with: GREEN.merge("createdAt" => "2026-12-31T18:00:00Z", "updatedAt" => "2026-12-31T18:04:30Z"))
      .answers(["run", "view"], with: GREEN)

    When
    timed = @runs.view(RUN, repo: "d3mlabs/fleet")
    bare = @runs.view(RUN)

    Then
    timed.created_at == Time.utc(2026, 12, 31, 18, 0, 0)
    timed.updated_at == Time.utc(2026, 12, 31, 18, 4, 30)
    bare.created_at.nil? && bare.updated_at.nil?
    @gh.calls.first.argv == ["run", "view", "42", "-R", "d3mlabs/fleet", "--json", "databaseId,url,status,conclusion,createdAt,updatedAt"]
  end

  test "an instant the forge spells another way is MalformedRunError" do
    Given
    @gh.answers(["run", "view"], with: GREEN.merge("updatedAt" => "yesterday"))

    When
    @runs.view(RUN)

    Then
    raises Dev::Lifecycle::WorkflowRuns::MalformedRunError
  end

  test "step_log reads the run's log in the repo and keeps one step's lines, the job and step columns and gh's timestamp stripped" do
    Given "gh's tab-separated log: job, step, timestamped text — two steps, the verb's among them"
    log = [
      "fleet\tDownload the plan\t2026-12-31T18:01:00.1234567Z fetching fleet-2.4.0.zip",
      "fleet\tdev runner\t2026-12-31T18:01:10.0000000Z d3mlabs/fleet@2.4.0 on mac1",
      "fleet\tdev runner\t2026-12-31T18:01:11.0000000Z   ✓ d3mlabs:ai-flow:agent as declared",
      "fleet\tdev runner\tno timestamp on this one",
      "fleet\tdev runner",
    ].join("\n")
    @gh.answers(["run", "view"], with: log)

    When
    lines = @runs.step_log(RUN, step: "dev runner", repo: "d3mlabs/fleet")

    Then
    lines == ["d3mlabs/fleet@2.4.0 on mac1", "  ✓ d3mlabs:ai-flow:agent as declared", "no timestamp on this one"]
    @gh.calls.map(&:argv) == [["run", "view", "42", "-R", "d3mlabs/fleet", "--log"]]
  end
end

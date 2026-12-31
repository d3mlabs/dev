# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"

# Records gh invocations and replays canned responses, mirroring
# RunnerSetupTest's RecordingExecutor pattern for the CLI boundary.
class RecordingPlanExecutor
  attr_reader :calls

  def initialize(responses)
    @responses = responses
    @calls = []
  end

  def capture(*argv, stdin: nil)
    @calls << { argv: argv, stdin: stdin }
    @responses.shift || ["", "unexpected call: #{argv.inspect}", false]
  end
end unless defined?(RecordingPlanExecutor)

transform!(RSpock::AST::Transformation)
class Dev::Plan::GithubIssuesTest < Minitest::Test
  ISSUE_JSON = JSON.generate(
    number: 5, title: "T", body: "B", updated_at: "2026-07-13T00:00:01Z",
    html_url: "https://github.com/d3mlabs/demo/issues/5",
  )

  test "get fetches and parses the issue" do
    Given "an executor replaying a gh api response"
    executor = RecordingPlanExecutor.new([[ISSUE_JSON, "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)

    When "getting the issue"
    issue = issues.get("d3mlabs/demo", 5)

    Then "the fields are parsed and gh was called with the issue path"
    issue.number == 5
    issue.updated_at == "2026-07-13T00:00:01Z"
    executor.calls.fetch(0)[:argv] == ["gh", "api", "repos/d3mlabs/demo/issues/5"]

    Cleanup
    nil
  end

  test "update PATCHes with the body as a stdin JSON payload (never argv)" do
    Given "an executor replaying a gh api response"
    executor = RecordingPlanExecutor.new([[ISSUE_JSON, "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)

    When "updating the issue body"
    issues.update("d3mlabs/demo", 5, body: "new body")

    Then "the request is a PATCH with --input - and the JSON on stdin"
    call = executor.calls.fetch(0)
    call[:argv] == ["gh", "api", "-X", "PATCH", "--input", "-", "repos/d3mlabs/demo/issues/5"]
    JSON.parse(call[:stdin]) == { "body" => "new body" }

    Cleanup
    nil
  end

  test "sub_issues reads the native list with assignees, and the blocked-by edges of the open ones that have any" do
    Given "a parent with three sub-issues: an agent step, a closed one, and a held one blocked by the other two"
    sub = lambda do |number, title, state, assignees, blocked_by|
      { "number" => number, "title" => title, "state" => state,
        "repository_url" => "https://api.github.com/repos/d3mlabs/demo",
        "assignees" => assignees.map { |login| { "login" => login } },
        "issue_dependencies_summary" => { "blocked_by" => blocked_by, "blocking" => 0 } }
    end
    page = [sub.call(2, "Shard A", "open", [], 0), sub.call(3, "Shard B", "closed", [], 1), sub.call(4, "Relock", "open", ["jpduchesne"], 2)]
    blockers = [
      { "number" => 2, "title" => "Shard A", "state" => "open", "repository_url" => "https://api.github.com/repos/d3mlabs/demo" },
      { "number" => 3, "title" => "Shard B", "state" => "closed", "repository_url" => "https://api.github.com/repos/d3mlabs/demo" },
    ]
    executor = RecordingPlanExecutor.new([[JSON.generate([page]), "", true], [JSON.generate([blockers]), "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)

    When "listing"
    entries = issues.sub_issues("d3mlabs/demo", 1)

    Then "the list was paginated, only #4's edges were fetched (open and blocked), and the entries carry everything the render needs"
    executor.calls.map { |call| call[:argv] } == [
      ["gh", "api", "--paginate", "--slurp", "repos/d3mlabs/demo/issues/1/sub_issues?per_page=100"],
      ["gh", "api", "--paginate", "--slurp", "repos/d3mlabs/demo/issues/4/dependencies/blocked_by?per_page=100"],
    ]
    entries.map(&:ref) == ["d3mlabs/demo#2", "d3mlabs/demo#3", "d3mlabs/demo#4"]
    entries.map(&:state) == %w[open closed open]
    entries.fetch(2).assignees == ["jpduchesne"]
    entries.fetch(2).blocked_by == ["d3mlabs/demo#2", "d3mlabs/demo#3"]
    entries.fetch(1).blocked_by == []

    Cleanup
    nil
  end

  test "sub_issues of a plan that was never split is an empty list — gh prints nothing for an empty paginated slurp" do
    Given "an executor replaying an empty response"
    executor = RecordingPlanExecutor.new([["", "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)

    Expect
    issues.sub_issues("d3mlabs/demo", 1) == []

    Cleanup
    nil
  end

  test "a failed, a malformed, and an incomplete sub-issues listing each raise the typed error" do
    Expect
    assert_raises(Dev::Plan::GithubIssues::Error) do
      Dev::Plan::GithubIssues.new(executor: RecordingPlanExecutor.new([["", "gh: Not Found (HTTP 404)", false]]))
        .sub_issues("d3mlabs/demo", 1)
    end.message.include?("gh api repos/d3mlabs/demo/issues/1/sub_issues failed")
    assert_raises(Dev::Plan::GithubIssues::Error) do
      Dev::Plan::GithubIssues.new(executor: RecordingPlanExecutor.new([["not json", "", true]]))
        .sub_issues("d3mlabs/demo", 1)
    end.message.include?("unexpected gh api response")
    assert_raises(Dev::Plan::GithubIssues::Error) do
      Dev::Plan::GithubIssues.new(executor: RecordingPlanExecutor.new([[JSON.generate([[{ "number" => 2 }]]), "", true]]))
        .sub_issues("d3mlabs/demo", 1)
    end.message.include?("unexpected gh api response")
    assert_raises(Dev::Plan::GithubIssues::Error) do
      Dev::Plan::GithubIssues.new(executor: RecordingPlanExecutor.new([[JSON.generate([[{ "number" => 2 }]]), "", true]]))
        .blocked_by("d3mlabs/demo", 4)
    end.message.include?("unexpected gh api response")

    Cleanup
    nil
  end

  test "an unauthenticated gh maps to an actionable error" do
    Given "an executor replaying gh's auth failure"
    executor = RecordingPlanExecutor.new([["", "To get started with GitHub CLI, please run:  gh auth login", false]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)

    When "getting an issue"
    issues.get("d3mlabs/demo", 5)

    Then
    raises Dev::Plan::GithubIssues::Error

    Cleanup
    nil
  end

  test "a parsed issue carries GitHub's numeric id — what the sub-issue and dependency endpoints key on" do
    Given "an executor replaying an issue with an id"
    json = JSON.generate(
      id: 6963361715, number: 189, title: "T", body: "B", updated_at: "2026-07-13T00:00:01Z",
      html_url: "https://github.com/d3mlabs/demo/issues/189",
    )
    issues = Dev::Plan::GithubIssues.new(executor: RecordingPlanExecutor.new([[json, "", true]]))

    Expect
    issues.get("d3mlabs/demo", 189).id == 6963361715

    Cleanup
    nil
  end

  test "add_sub_issue POSTs the child's id to the parent's sub_issues endpoint — in the parent's repo, which may not be the child's" do
    Given "an executor replaying the parent as the endpoint returns it"
    executor = RecordingPlanExecutor.new([[ISSUE_JSON, "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)
    parent = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 46)

    When "adding"
    issues.add_sub_issue(parent, sub_issue_id: 6963361715)

    Then "one POST, the id on stdin"
    call = executor.calls.fetch(0)
    call[:argv] == ["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/plans/issues/46/sub_issues"]
    JSON.parse(call[:stdin]) == { "sub_issue_id" => 6963361715 }

    Cleanup
    nil
  end

  test "add_blocked_by looks the blocker up for its id, then POSTs it to the blocked issue's dependencies endpoint" do
    Given "an executor replaying the blocker, then the edge"
    blocker_json = JSON.generate(
      id: 6963361715, number: 189, title: "T", body: "B", updated_at: "2026-07-13T00:00:01Z",
      html_url: "https://github.com/d3mlabs/demo/issues/189",
    )
    executor = RecordingPlanExecutor.new([[blocker_json, "", true], ["{}", "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)
    blocked = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 191)
    blocker = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 189)

    When "adding the edge"
    issues.add_blocked_by(blocked, blocker)

    Then "a GET of the blocker, then one POST with its id on stdin"
    executor.calls.map { |call| call[:argv] } == [
      ["gh", "api", "repos/d3mlabs/demo/issues/189"],
      ["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/demo/issues/191/dependencies/blocked_by"],
    ]
    JSON.parse(executor.calls.fetch(1)[:stdin]) == { "issue_id" => 6963361715 }

    Cleanup
    nil
  end

  test "add_blocked_by on a blocker whose response carries no id raises the typed error rather than POSTing a null" do
    Given "an executor replaying a blocker without an id"
    executor = RecordingPlanExecutor.new([[ISSUE_JSON, "", true]])
    issues = Dev::Plan::GithubIssues.new(executor: executor)
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When "adding the edge"
    issues.add_blocked_by(ref, ref)

    Then "it raises, and nothing was POSTed"
    raises Dev::Plan::GithubIssues::Error
    executor.calls.size == 1

    Cleanup
    nil
  end

  test "comment POSTs the body on stdin and returns the comment's id, URL and body read back" do
    Given
    executor = RecordingPlanExecutor.new([
      [JSON.generate(id: 3_141_592, html_url: "https://github.com/d3mlabs/demo/issues/5#issuecomment-3141592", body: "> ⏳ Building"), "", true],
    ])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    comment = Dev::Plan::GithubIssues.new(executor: executor).comment(ref, "> ⏳ Building")

    Then
    comment.id == 3_141_592
    comment.url == "https://github.com/d3mlabs/demo/issues/5#issuecomment-3141592"
    comment.body == "> ⏳ Building"
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/demo/issues/5/comments"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "body" => "> ⏳ Building" }
  end

  test "comments lists the issue's comments off the paginated endpoint, oldest first, each with its body" do
    Given
    page = [
      { "id" => 1, "html_url" => "https://github.com/d3mlabs/demo/issues/5#issuecomment-1", "body" => "> ⏳ Building" },
      { "id" => 2, "html_url" => "https://github.com/d3mlabs/demo/issues/5#issuecomment-2", "body" => nil },
    ]
    executor = RecordingPlanExecutor.new([[JSON.generate([page]), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    comments = Dev::Plan::GithubIssues.new(executor: executor).comments(ref)

    Then
    comments.map { |comment| [comment.id, comment.url, comment.body] } == [
      [1, "https://github.com/d3mlabs/demo/issues/5#issuecomment-1", "> ⏳ Building"],
      [2, "https://github.com/d3mlabs/demo/issues/5#issuecomment-2", ""],
    ]
    executor.calls.fetch(0)[:argv] == ["gh", "api", "--paginate", "--slurp", "repos/d3mlabs/demo/issues/5/comments?per_page=100"]
  end

  test "comments whose element lacks an id is the typed error" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate([[{ "html_url" => "https://github.com/d3mlabs/demo/issues/5#issuecomment-1" }]]), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).comments(ref)

    Then
    raises Dev::Plan::GithubIssues::Error
  end

  test "comment on a response #{label} raises the typed error" do
    Given
    executor = RecordingPlanExecutor.new([[response, "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).comment(ref, "x")

    Then
    raises Dev::Plan::GithubIssues::Error

    Where
    label                 | response
    "without a URL"       | JSON.generate(id: 1)
    "without an id"       | JSON.generate(html_url: "https://github.com/d3mlabs/demo/issues/5#issuecomment-1")
    "whose id is not one" | JSON.generate(id: "abc", html_url: "https://github.com/d3mlabs/demo/issues/5#issuecomment-1")
  end

  test "edit_comment PATCHes the comment by id with the body on stdin, and the body read back is the verdict" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate(id: 7, body: "> ✅ Built"), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).edit_comment(ref, 7, "> ✅ Built")

    Then
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "PATCH", "--input", "-", "repos/d3mlabs/demo/issues/comments/7"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "body" => "> ✅ Built" }
  end

  test "edit_comment is the typed error when #{label}" do
    Given
    executor = RecordingPlanExecutor.new([[out, err, ok]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).edit_comment(ref, 7, "> ✅ Built")

    Then
    error = raises(Dev::Plan::GithubIssues::Error)
    error.message.include?(words)

    Where
    label | out | err | ok | words
    "the comment is gone (a 404)" | "" | "gh: Not Found (HTTP 404)" | false | "HTTP 404"
    "the body read back is not the one written" | JSON.generate(id: 7, body: "> ⏳ Building") | "" | true | "read back with a body other than the one written"
    "the response carries no body" | "{}" | "" | true | "unexpected gh api response"
  end

  test "close_completed PATCHes the state and its reason: completed, never not planned" do
    Given
    executor = RecordingPlanExecutor.new([["{}", "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).close_completed(ref)

    Then
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "PATCH", "--input", "-", "repos/d3mlabs/demo/issues/5"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "state" => "closed", "state_reason" => "completed" }
    !Dev::Plan::GithubIssues.method_defined?(:close_not_planned)
  end

  test "collaborator_permission, default_branch and viewer_login read one field each off their endpoint" do
    Given
    executor = RecordingPlanExecutor.new([
      [JSON.generate(permission: "write"), "", true],
      [JSON.generate(default_branch: "main"), "", true],
      [JSON.generate(login: "JPDuchesne"), "", true],
    ])
    issues = Dev::Plan::GithubIssues.new(executor: executor)

    Expect
    issues.collaborator_permission("d3mlabs/demo", "maintainer") == "write"
    issues.default_branch("d3mlabs/demo") == "main"
    issues.viewer_login == "JPDuchesne"
    executor.calls.map { |call| call[:argv].last } == ["repos/d3mlabs/demo/collaborators/maintainer/permission", "repos/d3mlabs/demo", "user"]
  end

  test "#{reader} raises the typed error on a response missing its field" do
    Given
    executor = RecordingPlanExecutor.new([["{}", "", true]])

    When
    Dev::Plan::GithubIssues.new(executor: executor).public_send(reader, *args)

    Then
    raises Dev::Plan::GithubIssues::Error

    Where
    reader                     | args
    :collaborator_permission   | ["d3mlabs/demo", "x"]
    :default_branch            | ["d3mlabs/demo"]
    :viewer_login              | []
    :get                       | ["d3mlabs/demo", 5]
  end

  test "labels lists the issue's label names off the paginated endpoint" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate([[{ "name" => "held" }, { "name" => "manual" }]]), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    names = Dev::Plan::GithubIssues.new(executor: executor).labels(ref)

    Then
    names == ["held", "manual"]
    executor.calls.fetch(0)[:argv] == ["gh", "api", "--paginate", "--slurp", "repos/d3mlabs/demo/issues/5/labels?per_page=100"]
  end

  test "labels whose response has an unnamed label is the typed error" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate([[{ "color" => "f" }]]), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).labels(ref)

    Then
    raises Dev::Plan::GithubIssues::Error
  end

  test "add_labels POSTs the names on stdin and answers the labels read back from the response" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate([{ "name" => "bug" }, { "name" => "held" }]), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    names = Dev::Plan::GithubIssues.new(executor: executor).add_labels(ref, ["held"])

    Then
    names == ["bug", "held"]
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/demo/issues/5/labels"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "labels" => ["held"] }
  end

  class << self
    # The sub-issues list as gh slurps it: one page of issue objects with
    # ids. A class method, so a Where table (class scope) reads it too.
    def sub_issue_page(*numbers)
      JSON.generate([numbers.map { |n| { "id" => 100 + n, "number" => n, "repository_url" => "https://api.github.com/repos/d3mlabs/demo" } }])
    end
  end

  test "reorder_sub_issues PATCHes the priority endpoint once per consecutive pair, then reads the list back" do
    Given "a list in the wrong order, then the same list read back in the order written"
    page = self.class.method(:sub_issue_page)
    executor = RecordingPlanExecutor.new([
      [page.call(3, 2, 4), "", true], ["{}", "", true], ["{}", "", true], [page.call(2, 3, 4), "", true],
    ])
    parent = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 1)
    refs = [2, 3, 4].map { |n| Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: n) }

    When
    Dev::Plan::GithubIssues.new(executor: executor).reorder_sub_issues(parent, refs)

    Then "each sub-issue is placed after the one before it, by numeric id"
    writes = executor.calls.select { |call| call[:argv].include?("PATCH") }
    writes.map { |call| call[:argv] } == [["gh", "api", "-X", "PATCH", "--input", "-", "repos/d3mlabs/demo/issues/1/sub_issues/priority"]] * 2
    writes.map { |call| JSON.parse(call[:stdin]) } == [
      { "sub_issue_id" => 103, "after_id" => 102 }, { "sub_issue_id" => 104, "after_id" => 103 },
    ]
    executor.calls.size == 4
  end

  test "reorder_sub_issues writes nothing when the list already reads in that order" do
    Given
    executor = RecordingPlanExecutor.new([[self.class.sub_issue_page(2, 3), "", true]])
    parent = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 1)
    refs = [2, 3].map { |n| Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: n) }

    When
    Dev::Plan::GithubIssues.new(executor: executor).reorder_sub_issues(parent, refs)

    Then
    executor.calls.size == 1
  end

  test "reorder_sub_issues raises the typed error when #{label}" do
    Given
    executor = RecordingPlanExecutor.new(responses)
    parent = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 1)
    refs = [2, 3].map { |n| Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: n) }

    When
    Dev::Plan::GithubIssues.new(executor: executor).reorder_sub_issues(parent, refs)

    Then
    e = raises Dev::Plan::GithubIssues::Error
    e.message.include?(fragment)

    Where
    label                                | responses | fragment
    "a ref is not a sub-issue"           | [[sub_issue_page(2), "", true]] | "d3mlabs/demo#3 are not sub-issues"
    "the write fails"                    | [[sub_issue_page(3, 2), "", true], ["", "gh: Forbidden (HTTP 403)", false]]                    | "priority failed"
    "the read-back disagrees"            | [[sub_issue_page(3, 2), "", true], ["{}", "", true], [sub_issue_page(3, 2), "", true]]         | "read back as d3mlabs/demo#3, d3mlabs/demo#2"
    "an element has no id"               | [[JSON.generate([[{ "number" => 2, "repository_url" => "x/repos/d3mlabs/demo" }]]), "", true]] | "unexpected gh api response"
  end

  test "assign POSTs the one login and answers the assignees read back, the ones already there beside it" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate({ "assignees" => [{ "login" => "jp" }, { "login" => "al" }] }), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    logins = Dev::Plan::GithubIssues.new(executor: executor).assign(ref, "al")

    Then
    logins == ["jp", "al"]
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/demo/issues/5/assignees"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "assignees" => ["al"] }
  end

  # plans#139, *driving is claiming* (dev#1296): the release is the same
  # endpoint's DELETE, read back the same way.
  test "unassign DELETEs the one login and answers the assignees left" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate({ "assignees" => [{ "login" => "jp" }] }), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    logins = Dev::Plan::GithubIssues.new(executor: executor).unassign(ref, "al")

    Then
    logins == ["jp"]
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "DELETE", "--input", "-", "repos/d3mlabs/demo/issues/5/assignees"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "assignees" => ["al"] }
  end

  test "#{verb} raises #{error.name.split("::").last} when #{label}" do
    Given
    executor = RecordingPlanExecutor.new([[response, err, ok]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).public_send(verb, ref, "al")

    Then
    e = raises error
    e.message.include?(fragment)

    Where
    verb      | label                                   | response                                                | err                        | ok    | error                                     | fragment
    :assign   | "the write fails"                       | ""                                                      | "gh: Not Found (HTTP 404)" | false | Dev::Plan::GithubIssues::Error            | "assignees failed"
    :assign   | "the login is not among the readback"   | JSON.generate({ "assignees" => [{ "login" => "jp" }] }) | ""                         | true  | Dev::Plan::Issues::AssigneeUnchangedError | "al could not be assigned to d3mlabs/demo#5: not among its assignees after the write"
    :assign   | "the response is not an issue"          | "[]"                                                    | ""                         | true  | Dev::Plan::GithubIssues::Error            | "unexpected gh api response"
    :unassign | "the write fails"                       | ""                                                      | "gh: Not Found (HTTP 404)" | false | Dev::Plan::GithubIssues::Error            | "assignees failed"
    :unassign | "the login is still among the readback" | JSON.generate({ "assignees" => [{ "login" => "al" }] }) | ""                         | true  | Dev::Plan::Issues::AssigneeUnchangedError | "al could not be unassigned from d3mlabs/demo#5: still among its assignees after the write"
    :unassign | "the response is not an issue"          | "[]"                                                    | ""                         | true  | Dev::Plan::GithubIssues::Error            | "unexpected gh api response"
  end

  test "remove_label DELETEs the one label and answers what is left" do
    Given
    executor = RecordingPlanExecutor.new([[JSON.generate([{ "name" => "bug" }]), "", true]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    names = Dev::Plan::GithubIssues.new(executor: executor).remove_label(ref, "held")

    Then
    names == ["bug"]
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "DELETE", "repos/d3mlabs/demo/issues/5/labels/held"]
  end

  test "a labels write whose response is #{label} is the typed error" do
    Given
    executor = RecordingPlanExecutor.new([[response, err, ok]])
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5)

    When
    Dev::Plan::GithubIssues.new(executor: executor).add_labels(ref, ["held"])

    Then
    raises Dev::Plan::GithubIssues::Error

    Where
    label                 | response                          | err                          | ok
    "a refusal"           | ""                                | "gh: Not Found (HTTP 404)"   | false
    "not JSON"            | "not json"                        | ""                           | true
    "not a labels array"  | JSON.generate({ "name" => "x" })  | ""                           | true
    "an unnamed label"    | JSON.generate([{ "color" => "f" }]) | ""                         | true
  end
end

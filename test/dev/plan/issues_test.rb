# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_issues"

# Dev::Plan::Issues, the port every issue write goes through (plans#137,
# *`GithubIssues` behind a port, as `GitHubStore` is*): the adapter and
# the fake implement it method for method, the core holds the port and
# not the adapter, and no write to an issue is spelled outside the
# adapter. The last two are read off the source, as spawn_seams_test
# reads its invariant: the rule is about the code, so the code is read,
# and a stray `gh api -X PATCH` or a second `GithubIssues.new` is a
# failing build rather than the next incident.
transform!(RSpock::AST::Transformation)
class Dev::Plan::IssuesTest < Minitest::Test
  DEV_ROOT = File.expand_path("../../..", __dir__)

  # The one place the adapter is constructed: the plan's composition
  # root, where `Accessor` defaults its port.
  COMPOSITION_ROOT = "lib/dev/plan/accessor.rb"

  # Where a write to GitHub may be spelled: the two adapters over `gh`,
  # one class per resource — issues behind `Plan::Issues`, pull requests
  # behind `GithubPullRequests`.
  WRITE_SEAMS = %w[
    lib/dev/plan/github_issues.rb
    lib/dev/plan/github_pull_requests.rb
  ].freeze

  # A line that writes to GitHub: `gh issue edit`, or a `gh api` call
  # with a mutating verb, in any of the spellings dev uses (`method:
  # "PATCH"`, `"-X", "POST"`, `-X DELETE` inside one string).
  WRITE_PATTERN = /gh issue edit|["'](?:PATCH|POST|DELETE)["']|["']-X["']|-X\s+(?:PATCH|POST|DELETE)\b/

  test "the port names the issue writes, their readbacks, and the forge facts a pass reads" do
    Expect
    Dev::Plan::Issues.public_instance_methods(false).sort == [
      :add_blocked_by, :add_labels, :add_sub_issue, :assign, :blocked_by, :close_completed, :collaborator_permission,
      :comment, :comments, :create, :default_branch, :edit_comment, :get, :labels, :remove_label, :reorder_sub_issues,
      :sub_issues, :unassign, :update, :viewer_login,
    ]
  end

  # plans#139, *driving is claiming* (dev#1296): the claim is an assignee
  # write and its readback; the release its undoing.
  test "the fake's assign and unassign keep the assignees as GitHub would and answer them read back; a write that changes nothing is the port's typed refusal" do
    Given
    issues = FakePlanIssues.new
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 1)
    issues.seed_assignee(ref, "jp")
    stuck = FakePlanIssues.new.stick_assignees!
    stuck_with_jp = FakePlanIssues.new.stick_assignees!
    stuck_with_jp.seed_assignee(ref, "jp")

    When
    assigned = issues.assign(ref, "d3mlabs-buildhost")
    unassigned = issues.unassign(ref, "jp")

    Then
    assigned == ["jp", "d3mlabs-buildhost"]
    unassigned == ["d3mlabs-buildhost"]
    issues.assignees(ref) == ["d3mlabs-buildhost"]
    issues.writes == [[:assign, "d3mlabs/demo#1", "d3mlabs-buildhost"], [:unassign, "d3mlabs/demo#1", "jp"]]
    assert_raises(Dev::Plan::Issues::AssigneeUnchangedError) { stuck.assign(ref, "jp") }.message ==
      "jp could not be assigned to d3mlabs/demo#1: not among its assignees after the write"
    assert_raises(Dev::Plan::Issues::AssigneeUnchangedError) { stuck_with_jp.unassign(ref, "jp") }.message ==
      "jp could not be unassigned from d3mlabs/demo#1: still among its assignees after the write"
  end

  test "the port is abstract: only an adapter or a fake stands behind it" do
    When "the port itself is instantiated"
    Dev::Plan::Issues.new

    Then
    e = raises RuntimeError
    e.message.include?("abstract")
  end

  test "GithubIssues is the port's adapter: every method of the port, with its signature" do
    Given "the adapter"
    adapter = Dev::Plan::GithubIssues

    Expect "it is an Issues whose own error is the port's, and each port method is its own with the port's parameters and types"
    adapter < Dev::Plan::Issues
    Dev::Plan::GithubIssues::Error < Dev::Plan::Issues::Error
    port_methods.all? { |name| adapter.instance_method(name).owner == adapter && same_signature?(name, adapter) }
  end

  test "FakePlanIssues implements the port method for method" do
    Expect "every port method is the fake's own, with the port's parameters"
    port_methods.all? do |name|
      FakePlanIssues.instance_method(name).owner == FakePlanIssues &&
        shape(FakePlanIssues.instance_method(name).parameters) == shape(port_signature(name).parameters)
    end
    FakePlanIssues.new.is_a?(Dev::Plan::Issues)
  end

  test "the fake records each write and answers reads from what it holds" do
    Given "a fake holding one issue"
    issues = FakePlanIssues.new
    ref = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 1)
    created = issues.create("d3mlabs/demo", title: "Plan", body: "# Plan\n")

    When "a body, a label, a comment and a closure are written"
    issues.update("d3mlabs/demo", 1, body: "# Plan\n\nMore.\n")
    issues.add_labels(ref, ["held"])
    posted = issues.comment(ref, "⏳")
    issues.edit_comment(ref, posted.id, "✅")
    issues.remove_label(ref, "held")
    issues.close_completed(ref)

    Then "the reads answer the state the writes left, and the writes are the record, in order"
    created.number == 1
    issues.get("d3mlabs/demo", 1).body == "# Plan\n\nMore.\n"
    issues.labels(ref) == []
    issues.comments(ref).map(&:body) == ["✅"]
    issues.closed_completed == ["d3mlabs/demo#1"]
    issues.writes.map(&:first) == [:create, :update, :add_labels, :comment, :edit_comment, :remove_label, :close_completed]
  end

  test "no write to an issue is spelled outside the adapters" do
    Given "every Ruby source under lib/dev/plan, comments stripped"
    sources = plan_sources

    When "looking for lines that write to GitHub"
    writing = sources.select { |relative, code| code.match?(WRITE_PATTERN) && !WRITE_SEAMS.include?(relative) }.keys

    Then "none is outside the adapters, and the adapters still spell theirs — the pattern reads what it is meant to"
    writing == []
    WRITE_SEAMS.all? { |seam| sources.fetch(seam).match?(WRITE_PATTERN) }
  end

  test "the adapter is constructed in the composition root alone" do
    Given "every Ruby source under lib/dev/plan, comments stripped"
    sources = plan_sources

    When "looking for where GithubIssues is constructed"
    constructing = sources.select { |_relative, code| code.match?(/GithubIssues\.new\b/) }.keys

    Then "the composition root is the one place, once"
    constructing == [COMPOSITION_ROOT]
    sources.fetch(COMPOSITION_ROOT).scan(/GithubIssues\.new\b/).size == 1
  end

  private

  # @return [Array<Symbol>] the port's methods, sorted
  def port_methods
    Dev::Plan::Issues.public_instance_methods(false).sort
  end

  # @return [T::Private::Methods::Signature] the port's declared sig for `name`
  def port_signature(name)
    T::Utils.signature_for_method(Dev::Plan::Issues.instance_method(name))
  end

  # Whether `klass`'s `name` carries the port's sig: the same parameters,
  # positional and keyword types, and return type.
  def same_signature?(name, klass)
    expected = port_signature(name)
    actual = T::Utils.signature_for_method(klass.instance_method(name))
    actual.parameters == expected.parameters &&
      actual.arg_types == expected.arg_types &&
      actual.kwarg_types == expected.kwarg_types &&
      actual.return_type == expected.return_type
  end

  # A parameter list's shape: each positional by kind, each keyword by
  # kind and name — a fake's `_owner_repo` is the port's `owner_repo`.
  def shape(parameters)
    parameters.map { |kind, name| %i[key keyreq].include?(kind) ? [kind, name] : kind }
  end

  # @return [Hash{String => String}] each source under lib/dev/plan by its
  #   repo-relative path, comment lines dropped
  def plan_sources
    Dir.glob("lib/dev/plan/**/*.rb", base: DEV_ROOT).sort.to_h do |relative|
      code = File.readlines(File.join(DEV_ROOT, relative)).reject { |line| line.lstrip.start_with?("#") }.join
      [relative, code]
    end
  end
end

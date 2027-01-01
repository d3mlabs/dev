# typed: false
# frozen_string_literal: true

require "dev/plan"
require "json"

# GitHub over a plan of the test's own, answering each of the store's
# queries by its text: every sized connection is cut to the page this
# GitHub is built with and handed out with a cursor (the index of the
# node after the page), so one plan reads through pages of any size —
# whole in one page, or sized and followed by cursor — and the two reads
# are compared (plans#136). Issues are issue objects as the GraphQL
# query returns them, with their connections whole and `subIssues` as
# the sub-issues' `[repo, number]` keys; PRs are PR objects with their
# labels whole. A real CommandLine subclass, since the store's typed
# seam takes one.
class FixtureGitHub < Dev::Plan::CommandLine
  Store = Dev::Plan::GitHubStore
  attr_reader :calls

  def initialize(issues:, pull_requests:, rate_limit:, sub_issues:, blockers:, pull_requests_page:, labels:)
    super()
    @issues = issues.to_h { |issue| [[issue.dig("repository", "nameWithOwner"), issue.fetch("number")], issue] }
    @pull_requests = pull_requests.to_h { |pr| [[pr.dig("repository", "nameWithOwner"), pr.fetch("number")], pr] }
    @rate_limit = rate_limit
    @pages = { sub_issues: sub_issues, blockers: blockers, pull_requests: pull_requests_page, labels: labels }
    @calls = []
  end

  def capture(*argv, stdin: nil)
    @calls << { argv: argv, stdin: stdin }
    request = JSON.parse(stdin)
    [JSON.generate("data" => { "rateLimit" => @rate_limit }.merge(answer(request.fetch("query"), request.fetch("variables")))), "", true]
  end

  private

  def answer(query, variables)
    key = ["#{variables.fetch("owner")}/#{variables.fetch("name")}", variables.fetch("number")]
    after = variables["after"]
    case query
    when Store::PLAN_QUERY then issue_answer(key) { |issue| node_fields(issue).merge("subIssues" => sub_issues_page(issue, 0)) }
    when Store::LEAF_QUERY then issue_answer(key) { |issue| node_fields(issue) }
    when Store::SUB_ISSUES_QUERY then issue_answer(key) { |issue| { "subIssues" => sub_issues_page(issue, Integer(after)) } }
    when Store::BLOCKERS_QUERY then issue_answer(key) { |issue| { "blockedBy" => page(issue.fetch("blockedBy"), :blockers, Integer(after)) } }
    when Store::BLOCKING_QUERY then issue_answer(key) { |issue| { "blocking" => page(blocking_of(issue), :blockers, Integer(after || 0)) } }
    when Store::PULL_REQUESTS_QUERY then issue_answer(key) { |issue| { "closedByPullRequestsReferences" => pull_requests_page(issue, Integer(after)) } }
    when Store::PULL_REQUEST_LABELS_QUERY
      { "repository" => { "pullRequest" => { "labels" => page(@pull_requests.fetch(key).fetch("labels"), :labels, Integer(after)) } } }
    else raise ArgumentError, "FixtureGitHub does not answer this query"
    end
  end

  def issue_answer(key)
    issue = @issues[key]
    { "repository" => { "issue" => issue && yield(issue) } }
  end

  # The issue's NodeFields: its blockers and PRs as first pages, no sub-issues.
  def node_fields(issue)
    issue.reject { |field, _| field == "subIssues" }
      .merge("blockedBy" => page(issue.fetch("blockedBy"), :blockers, 0), "closedByPullRequestsReferences" => pull_requests_page(issue, 0))
  end

  # The `blocking` connection GitHub derives from every other issue's
  # `blockedBy`: the issues of this GitHub whose blockers name the issue.
  def blocking_of(issue)
    key = [issue.dig("repository", "nameWithOwner"), issue.fetch("number")]
    dependents = @issues.values.select do |candidate|
      candidate.dig("blockedBy", "nodes").any? { |blocker| [blocker.dig("repository", "nameWithOwner"), blocker.fetch("number")] == key }
    end
    { "nodes" => dependents.map { |dependent| { "number" => dependent.fetch("number"), "repository" => dependent.fetch("repository") } } }
  end

  def sub_issues_page(issue, from)
    page({ "nodes" => issue.fetch("subIssues").map { |key| node_fields(@issues.fetch(key)) } }, :sub_issues, from)
  end

  def pull_requests_page(issue, from)
    prs = issue.dig("closedByPullRequestsReferences", "nodes").map { |pr| pr.merge("labels" => page(pr.fetch("labels"), :labels, 0)) }
    page({ "nodes" => prs }, :pull_requests, from)
  end

  def page(connection, kind, from)
    nodes = connection.fetch("nodes")
    to = [from + @pages.fetch(kind), nodes.size].min
    { "pageInfo" => { "hasNextPage" => to < nodes.size, "endCursor" => to.to_s }, "nodes" => nodes[from...to] }
  end
end unless defined?(FixtureGitHub)

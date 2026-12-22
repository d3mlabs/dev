# typed: false
# frozen_string_literal: true

require "dev/plan"

# An in-memory Dev::Plan::GithubRuns — what GitHub's listing of the plan
# workflow shows for each node, the forge behind it not reproducible in
# a temp dir. A test seeds each node's latest run; `latest` answers the
# seeded ones among the refs asked and records every ask, so a test
# asserts the verb read runs only when an edit reached a node.
class FakePlanRuns
  # @return [Array<Array<Dev::Plan::IssueRef>>] the refs of every `latest` call
  attr_reader :asked

  def initialize
    @runs = {}
    @asked = []
  end

  # @param ref [Dev::Plan::IssueRef]
  # @param run [Dev::Plan::Run]
  # @return [FakePlanRuns] self
  def seed(ref, run)
    @runs[ref] = run
    self
  end

  def latest(refs)
    @asked << refs
    @runs.slice(*refs)
  end
end

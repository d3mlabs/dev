# typed: false
# frozen_string_literal: true

require "dev/plan"

# An in-memory Dev::Plan::Store — the one port the graph reads through,
# the forge behind it not reproducible in a temp dir. Issues are added
# with their facts (parent, blockers, labels, closure, PR, body); `fetch`
# assembles a plan from them as GitHub would (the root and its direct
# sub-issues), `fetch_leaf` the node alone, `open_plans` lists a repo's
# open, parentless issues, `blocking` the issues whose blockers name the
# ref. Each fetch is recorded — a leaf read apart
# from a plan read, since they cost differently on GitHub (plans#136) —
# so a test asserts what the reader loaded, not only what it showed; an
# unknown ref is the store's refusal.
class FakePlanStore < Dev::Plan::Store
  # @return [Array<Dev::Plan::IssueRef>] every ref read whole, in order
  attr_reader :fetched

  # @return [Array<Dev::Plan::IssueRef>] every ref read as a leaf, in order
  attr_reader :leaf_fetched

  def initialize
    super
    @issues = {}
    @fetched = []
    @leaf_fetched = []
    @refusals = []
    @label_source = nil
  end

  class << self
    # A templated body: the `### Scope` subsections filled from the given
    # lists, a goal and success criteria present unless blanked.
    #
    # @param provides [Array<String>] Provides entries, each "`name` — what"
    # @param consumes [Array<String>] Consumes entries, each "`name` — ref"
    # @param goal [String] the Problem / Opportunity prose
    # @param success [String] the Success criteria prose
    # @param extra [String] markdown appended after Scope
    # @return [String]
    def templated_body(title:, provides: ["`thing` — the thing"], consumes: [], goal: "Why.", success: "- it works",
      extra: "")
      <<~MARKDOWN
        # #{title}

        ## Problem / Opportunity

        #{goal}

        ## Success criteria

        #{success}

        ### Scope

        #### In

        The work.

        #### Out

        The rest.

        #### Provides

        #{provides.map { |entry| "- #{entry}" }.join("\n")}

        #### Consumes

        #{consumes.map { |entry| "- #{entry}" }.join("\n")}

        #{extra}
      MARKDOWN
    end
  end

  # Register an issue.
  #
  # @param ref [String] "owner/repo#n"
  # @param title [String]
  # @param body [String, nil] nil for an opaque one-line body
  # @param parent [String, nil] "owner/repo#n"
  # @param blocked_by [Array<String>]
  # @param labels [Array<String>]
  # @param assignees [Array<String>]
  # @param closure [Dev::Plan::Closure, nil]
  # @param pull_request [Dev::Plan::PullRequest, nil]
  # @param author [String] the body's author login
  # @param updated_at [String] GitHub's `updated_at`
  # @return [FakePlanStore] self
  def add(ref, title: "Issue #{ref}", body: nil, parent: nil, blocked_by: [], labels: [], assignees: [], closure: nil,
    pull_request: nil, author: "maintainer", updated_at: "2026-12-19T09:00:00Z")
    issue_ref = parse(ref)
    @issues[issue_ref] = {
      title: title,
      body: body || "# #{title}\n\nA bug.\n",
      parent: parent && parse(parent),
      blocked_by: blocked_by.map { |text| parse(text) },
      labels: labels,
      assignees: assignees,
      closure: closure,
      pull_request: pull_request,
      author: author,
      updated_at: updated_at,
    }
    self
  end

  # Script the next `fetch` to raise `error` instead of answering — GitHub
  # refusing the read: its rate limit spent, or anything else.
  #
  # @param error [Exception]
  # @return [FakePlanStore] self
  def refuse_next(error)
    @refusals << error
    self
  end

  # Read every node's labels off an issues fake instead of what `add`
  # registered — the one forge behind both ports: a label one actor
  # writes through `Dev::Plan::Issues` is what another reads through
  # the store on its next fetch (plans#128's `rework` label).
  #
  # @param issues [Dev::Plan::Issues] the fake whose `labels` answer
  # @return [FakePlanStore] self
  def labels_from(issues)
    @label_source = issues
    self
  end

  def fetch(ref)
    @fetched << ref
    refuse(ref)
    Dev::Plan::Plan.new(root: node(ref), nodes: children_of(ref).map { |child| node(child) })
  end

  def fetch_leaf(ref)
    @leaf_fetched << ref
    refuse(ref)
    node(ref)
  end

  def open_plans(owner_repo)
    @issues.keys.select { |ref| ref.owner_repo == owner_repo && @issues[ref][:parent].nil? && @issues[ref][:closure].nil? }
  end

  def blocking(ref)
    refuse(ref)
    @issues.keys.select { |candidate| @issues[candidate][:blocked_by].include?(ref) }
  end

  private

  # The scripted refusal, if any; else the store's own for a ref it does
  # not hold.
  def refuse(ref)
    refusal = @refusals.shift
    raise refusal if refusal
    raise Dev::Plan::Store::UnreadableError, "#{ref} cannot be read" unless @issues.key?(ref)
  end

  def parse(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  def children_of(ref)
    @issues.keys.select { |candidate| @issues[candidate][:parent] == ref }
  end

  def node(ref)
    facts = @issues.fetch(ref)
    Dev::Plan::Node.new(
      ref: ref,
      title: facts[:title],
      body: Dev::Plan::Body.parse(facts[:body], owner_repo: ref.owner_repo),
      closure: facts[:closure],
      labels: @label_source ? @label_source.labels(ref) : facts[:labels],
      assignees: facts[:assignees],
      blocked_by: facts[:blocked_by],
      pull_request: facts[:pull_request],
      parent: facts[:parent],
      sub_issue_count: children_of(ref).size,
      author: facts[:author],
      updated_at: facts[:updated_at],
    )
  end
end

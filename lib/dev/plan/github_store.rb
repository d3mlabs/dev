# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require_relative "body"
require_relative "closure"
require_relative "command_line"
require_relative "head_commit"
require_relative "issue_ref"
require_relative "issues"
require_relative "node"
require_relative "plan"
require_relative "pull_request"
require_relative "read_meter"
require_relative "rework_count"
require_relative "store"
require_relative "workflows_patch"

module Dev
  module Plan
    # The Store over GitHub, through the authenticated `gh` CLI's GraphQL
    # endpoint: one query loads a plan whole — the issue, its sub-issues,
    # each one's labels, assignees, parent, `blockedBy` edges, sub-issue
    # count and the PRs that reference it for closing; `blocking` reads
    # the other end of a node's edges on its own, when an event names the
    # node (plans#121). The query rides stdin (`--input -`) so a body
    # never hits argv.
    #
    # The PR a node's pass left is read from the issue's closing
    # references: the one on the node's `ai/<n>-…` branch when there is
    # one, else a merged one, else an open one; a closed, unmerged PR is no
    # mark. A closed issue with no state reason (GitHub's older closures)
    # reads as completed; a duplicate as not planned.
    #
    # Every query asks `rateLimit { cost remaining resetAt }` beside what
    # it reads and records the answer on the read meter (plans#136): what
    # the query cost against the login's hour, what is left, and when the
    # hour resets — the number a driver's `budget` says per pass, and the
    # reset a rate-limited read is held to.
    #
    # GitHub prices a query by the pages it declares, not the data it
    # returns: the requests its connections would take were every page
    # full, summed down the nesting, divided by a hundred and rounded,
    # one point the least. So every page here is sized to the org's
    # plans (plans#136) and a `first:` is a page, never a cap: a
    # connection that overflows its page is read on page by page until
    # `hasNextPage` is false, so the plan read is the same whatever the
    # sizes — only its price moves. A plan costs 4 points, a leaf read
    # through `fetch_leaf` 1, and each open PR that is 💥 conflicting or
    # ❌ red one more for the facts the `rework` derivation reads off it
    # (dev#1338); the recipe for sizing the pages again is *The read
    # budget* in docs/agents.md.
    class GitHubStore < Store
      extend T::Sig

      # gh failed for a reason other than the issue being unreadable.
      class Error < RuntimeError; end

      # The plan query's page sizes, chosen from the org's plans as
      # measured on 2026-12-28 — the last hundred issues and PRs of each
      # repo (plans#136 § Background; the queries are in docs/agents.md,
      # *The read budget*). Sub-issue counts above zero: plans 53, 30,
      # 29, 26, 26, 24, 18, 18, 15, 15, 9, 9; dev 7; ai-flow 1 — fifty
      # covers every plan but plans#50's 53, which reads on by one more
      # page, and leaves the thirties room to grow; thirty would cost 2
      # points, a plan at its edge paying a second page the day it gains
      # a node.
      # Closing PRs per issue: plans at most 1, dev at most 2 (one issue
      # in a hundred), ai-flow at most 1 — two covers all but one issue
      # in three hundred. Labels per PR: none anywhere but three ai-flow
      # PRs with 2 — three covers every PR seen, with room for one more.
      # The cost: 50 × (4 connections a node declares + 2 PRs × 2) + the
      # root's own 9 = 409 requests → 4 points; a leaf without the
      # sub-issue page, 8 → 1. Change a size with the measurement that
      # moved it beside it, and the cost test's recorded responses with
      # it (`bin/record-plan-queries.rb`).
      SUB_ISSUES_PAGE = 50
      PULL_REQUESTS_PAGE = 2
      PULL_REQUEST_LABELS_PAGE = 3
      # The page of a blocker or open-plan listing: GitHub's ceiling, and
      # still a page — an overflow is read on like any other's.
      PAGE = 100
      # What every sized connection asks beside its nodes, so an overflow
      # is known and read on.
      PAGE_INFO = "pageInfo { hasNextPage endCursor }"
      UNREADABLE_TYPES = T.let(%w[NOT_FOUND FORBIDDEN].freeze, T::Array[String])
      # How gh says the hour's GraphQL budget is spent: the error type
      # when the query ran, the stderr line when gh refused before it did.
      RATE_LIMITED_TYPE = "RATE_LIMITED"
      RATE_LIMITED_TEXT = "API rate limit exceeded"
      # Seconds a rate-limited read is held when the reset cannot be read.
      RATE_LIMIT_FALLBACK = 60
      # What every query asks beside its read: the points it cost, the
      # points left in the hour, and when the hour resets.
      RATE_LIMIT_FIELDS = "rateLimit { cost remaining resetAt }"

      # A PR that references an issue for closing, with the page of its
      # labels: what a node's `pull_request` is read from.
      PULL_REQUEST_FIELDS = T.let(<<~GRAPHQL.freeze, String)
        fragment PullRequestFields on PullRequest {
          number title url body merged state headRefName mergeable
          repository { nameWithOwner }
          labels(first: #{PULL_REQUEST_LABELS_PAGE}) { #{PAGE_INFO} nodes { name } }
          commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
        }
      GRAPHQL

      # A blocker as an edge names it.
      BLOCKER_FIELDS = "number repository { nameWithOwner }"

      NODE_FIELDS = T.let(<<~GRAPHQL.freeze, String)
        fragment NodeFields on Issue {
          number title body state stateReason updatedAt
          author { login }
          repository { nameWithOwner }
          labels(first: 50) { nodes { name } }
          assignees(first: 20) { nodes { login } }
          parent { number repository { nameWithOwner } }
          subIssuesSummary { total }
          blockedBy(first: #{PAGE}) { #{PAGE_INFO} nodes { #{BLOCKER_FIELDS} } }
          closedByPullRequestsReferences(first: #{PULL_REQUESTS_PAGE}, includeClosedPrs: true) {
            #{PAGE_INFO}
            nodes { ...PullRequestFields }
          }
        }
        #{PULL_REQUEST_FIELDS}
      GRAPHQL

      # The plan whole: the issue and the first page of its sub-issues.
      PLAN_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issue(number: $number) {
              ...NodeFields
              subIssues(first: #{SUB_ISSUES_PAGE}) { #{PAGE_INFO} nodes { ...NodeFields } }
            }
          }
        }
        #{NODE_FIELDS}
      GRAPHQL

      # The node alone, no sub-issue page: `fetch_leaf`'s read.
      LEAF_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issue(number: $number) { ...NodeFields }
          }
        }
        #{NODE_FIELDS}
      GRAPHQL

      # The pages after the first of each sized connection, each read
      # from the cursor the page before ended on.
      SUB_ISSUES_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!, $after: String!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issue(number: $number) {
              subIssues(first: #{SUB_ISSUES_PAGE}, after: $after) { #{PAGE_INFO} nodes { ...NodeFields } }
            }
          }
        }
        #{NODE_FIELDS}
      GRAPHQL

      BLOCKERS_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!, $after: String!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issue(number: $number) {
              blockedBy(first: #{PAGE}, after: $after) { #{PAGE_INFO} nodes { #{BLOCKER_FIELDS} } }
            }
          }
        }
      GRAPHQL

      # The issues the ref blocks (`blocking`), a page at a time — the
      # first page asked with a null `after`, each next one from where
      # the one before ended: `blocking`'s one read, never part of a node's.
      BLOCKING_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!, $after: String) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issue(number: $number) {
              blocking(first: #{PAGE}, after: $after) { #{PAGE_INFO} nodes { #{BLOCKER_FIELDS} } }
            }
          }
        }
      GRAPHQL

      PULL_REQUESTS_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!, $after: String!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issue(number: $number) {
              closedByPullRequestsReferences(first: #{PULL_REQUESTS_PAGE}, after: $after, includeClosedPrs: true) {
                #{PAGE_INFO}
                nodes { ...PullRequestFields }
              }
            }
          }
        }
        #{PULL_REQUEST_FIELDS}
      GRAPHQL

      PULL_REQUEST_LABELS_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!, $after: String!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              labels(first: #{PULL_REQUEST_LABELS_PAGE}, after: $after) { #{PAGE_INFO} nodes { name } }
            }
          }
        }
      GRAPHQL

      # The facts the `rework` derivation reads off a 💥 or ❌ PR
      # (dev#1338): who made the head commit, and the PR's comments for
      # the count the driver keeps there. Read for such a PR alone — one
      # point each, a page of comments and no other connection — so a
      # plan with no PR to rework costs what it did.
      REWORK_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              commits(last: 1) { nodes { commit { message author { name email user { login } } } } }
              comments(last: #{PAGE}) { nodes { databaseId url body } }
            }
          }
        }
      GRAPHQL

      # Where each sized connection sits in its follow query's `data`.
      SUB_ISSUES_PATH = T.let(%w[repository issue subIssues].freeze, T::Array[String])
      BLOCKERS_PATH = T.let(%w[repository issue blockedBy].freeze, T::Array[String])
      BLOCKING_PATH = T.let(%w[repository issue blocking].freeze, T::Array[String])
      PULL_REQUESTS_PATH = T.let(%w[repository issue closedByPullRequestsReferences].freeze, T::Array[String])
      PULL_REQUEST_LABELS_PATH = T.let(%w[repository pullRequest labels].freeze, T::Array[String])

      OPEN_PLANS_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $after: String) {
          #{RATE_LIMIT_FIELDS}
          repository(owner: $owner, name: $name) {
            issues(states: OPEN, first: #{PAGE}, after: $after, orderBy: { field: CREATED_AT, direction: ASC }) {
              pageInfo { hasNextPage endCursor }
              nodes { number parent { number } }
            }
          }
        }
      GRAPHQL

      # @param executor [CommandLine] the CLI boundary (injectable for tests)
      # @param meter [ReadMeter] where every query's `rateLimit` answer is
      #   recorded — the driver's, shared so it reads what its pass cost;
      #   a one-shot read's own otherwise
      sig { params(executor: CommandLine, meter: ReadMeter).void }
      def initialize(executor: CommandLine.new, meter: ReadMeter.new)
        super()
        @executor = executor
        @meter = meter
      end

      sig { override.params(ref: IssueRef).returns(Plan) }
      def fetch(ref)
        issue = issue_of(PLAN_QUERY, ref)
        sub_issues = every_node(issue.fetch("subIssues"), SUB_ISSUES_QUERY, ref, SUB_ISSUES_PATH)
        Plan.new(root: to_node(issue), nodes: sub_issues.map { |data| to_node(data) })
      rescue KeyError, TypeError => e
        raise Error, "unexpected gh api response for #{ref}: #{e.message}"
      end

      sig { override.params(ref: IssueRef).returns(Node) }
      def fetch_leaf(ref)
        to_node(issue_of(LEAF_QUERY, ref))
      rescue KeyError, TypeError => e
        raise Error, "unexpected gh api response for #{ref}: #{e.message}"
      end

      # The issues the ref blocks, every page read: a dependent the
      # caller cannot see is null in GitHub's answer and left out.
      sig { override.params(ref: IssueRef).returns(T::Array[IssueRef]) }
      def blocking(ref)
        data = graphql(BLOCKING_QUERY, variables(ref).merge("after" => nil))
        raise Store::UnreadableError, "#{ref} cannot be read" if data.dig("repository", "issue").nil?

        dependents = every_node(connection_at(data, BLOCKING_PATH), BLOCKING_QUERY, ref, BLOCKING_PATH)
        dependents.compact.map { |dependent| ref_of(dependent) }
      rescue KeyError, TypeError => e
        raise Error, "unexpected gh api response for #{ref}: #{e.message}"
      end

      sig { override.params(owner_repo: String).returns(T::Array[IssueRef]) }
      def open_plans(owner_repo)
        owner, name = owner_repo.split("/", 2)
        roots = T.let([], T::Array[IssueRef])
        after = T.let(nil, T.nilable(String))
        loop do
          data = graphql(OPEN_PLANS_QUERY, { "owner" => owner, "name" => name, "after" => after })
          issues = data.dig("repository", "issues")
          raise Store::UnreadableError, "#{owner_repo} cannot be read" if issues.nil?

          issues.fetch("nodes").each do |issue|
            roots << IssueRef.new(owner_repo: owner_repo, number: Integer(issue.fetch("number"))) if issue["parent"].nil?
          end
          break unless issues.dig("pageInfo", "hasNextPage")

          after = issues.dig("pageInfo", "endCursor")
        end
        roots
      rescue KeyError, TypeError => e
        raise Error, "unexpected gh api response for #{owner_repo}: #{e.message}"
      end

      private

      # Read an issue by one of the issue queries.
      #
      # @param query [String] `PLAN_QUERY` or `LEAF_QUERY`
      # @param ref [IssueRef]
      # @return [Hash] the issue object with NodeFields
      # @raise [Store::UnreadableError] a repository that resolves with no such issue
      # @raise [KeyError, TypeError] an answer of another shape
      sig { params(query: String, ref: IssueRef).returns(T::Hash[String, T.untyped]) }
      def issue_of(query, ref)
        issue = graphql(query, variables(ref)).dig("repository", "issue")
        raise Store::UnreadableError, "#{ref} cannot be read" if issue.nil?

        issue
      end

      # Every node of a sized connection: the first page's, then each page
      # after it read from where the page before ended until `hasNextPage`
      # is false — a `first:` is a page, never a cap.
      #
      # @param page [Hash] the connection as the query that declared it returned it
      # @param query [String] the query reading the connection alone from `$after`
      # @param owner [IssueRef] the issue or PR the connection hangs off
      # @param path [Array<String>] where the connection sits in the follow query's `data`
      # @return [Array<Hash, nil>] the nodes in GitHub's order; a node the
      #   caller cannot see (a blocker in a private repo) is null
      # @raise [KeyError, TypeError] a page without its `pageInfo`, or an overflow without an `endCursor`
      sig do
        params(page: T::Hash[String, T.untyped], query: String, owner: IssueRef, path: T::Array[String])
          .returns(T::Array[T.untyped])
      end
      def every_node(page, query, owner, path)
        nodes = T.let(page.fetch("nodes").dup, T::Array[T.untyped])
        while page.fetch("pageInfo").fetch("hasNextPage") == true
          after = T.cast(page.fetch("pageInfo").fetch("endCursor"), String)
          page = connection_at(graphql(query, variables(owner).merge("after" => after)), path)
          nodes.concat(page.fetch("nodes"))
        end
        nodes
      end

      # @param data [Hash] a follow query's `data`
      # @param path [Array<String>] the keys down to the connection
      # @return [Hash] the connection's page
      # @raise [KeyError, TypeError] a shape other than the query's
      sig { params(data: T::Hash[String, T.untyped], path: T::Array[String]).returns(T::Hash[String, T.untyped]) }
      def connection_at(data, path)
        path.reduce(data) { |object, key| T.cast(object.fetch(key), T::Hash[String, T.untyped]) }
      end

      # @param ref [IssueRef] an issue or a PR
      # @return [Hash] the `owner`, `name` and `number` every query takes
      sig { params(ref: IssueRef).returns(T::Hash[String, T.untyped]) }
      def variables(ref)
        owner, name = ref.owner_repo.split("/", 2)
        { "owner" => owner, "name" => name, "number" => ref.number }
      end

      # Run one query; its `rateLimit` answer onto the meter, the `data`
      # object back.
      #
      # @param query [String]
      # @param variables [Hash]
      # @return [Hash]
      # @raise [Store::UnreadableError] a NOT_FOUND or FORBIDDEN error
      # @raise [Store::RateLimitedError] the hour's budget spent
      # @raise [Error] any other gh failure, or an answer without its `rateLimit`
      sig { params(query: String, variables: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def graphql(query, variables)
        payload = JSON.generate({ "query" => query, "variables" => variables })
        out, err, ok = @executor.capture("gh", "api", "graphql", "--input", "-", stdin: payload)
        refuse(out, err) unless ok

        data = parse(out).fetch("data")
        meter(data.fetch("rateLimit"))
        data
      rescue KeyError, TypeError, ArgumentError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Record what the query cost, as its own answer says.
      #
      # @param rate_limit [Hash] the answer's `rateLimit` object
      # @return [void]
      # @raise [KeyError, TypeError, ArgumentError] a block of another shape
      sig { params(rate_limit: T::Hash[String, T.untyped]).void }
      def meter(rate_limit)
        @meter.record(
          cost: Integer(rate_limit.fetch("cost")),
          remaining: Integer(rate_limit.fetch("remaining")),
          resets_at: Time.iso8601(rate_limit.fetch("resetAt").to_s).utc,
        )
      end

      # Name a failed call: a missing or unauthenticated gh, an issue the
      # caller cannot read, the hour's budget spent, or whatever gh said.
      #
      # @param out [String] gh's stdout — GraphQL errors as JSON, when the query ran
      # @param err [String] gh's stderr
      # @return [void]
      # @raise [Store::UnreadableError, Store::RateLimitedError, Error]
      sig { params(out: String, err: String).void }
      def refuse(out, err)
        raise Error, "gh CLI not found — install it with: brew install gh" if err.include?("No such file")
        raise Error, "gh is not authenticated — run: gh auth login" if err.include?("gh auth login")

        errors = errors_in(out)
        messages = errors.map { |error| error["message"] }.join("; ")
        raise Store::UnreadableError, messages if errors.any? { |error| UNREADABLE_TYPES.include?(error["type"]) }

        said = err.strip.empty? ? messages : err.strip
        rate_limited = err.include?(RATE_LIMITED_TEXT) || errors.any? { |error| error["type"] == RATE_LIMITED_TYPE }
        raise Store::RateLimitedError.new(said, resets_at: rate_limit_reset) if rate_limited

        raise Error, "gh api graphql failed: #{said}"
      end

      # When GraphQL's budget is whole again: as the last query's own
      # answer said, when one has been seen — exact, and already paid
      # for — else as the REST `rate_limit` resource says, a read that
      # costs no GraphQL point but lags the truth by minutes; a minute
      # from now when that cannot be read either.
      #
      # @return [Time]
      sig { returns(Time) }
      def rate_limit_reset
        metered = @meter.budget
        return metered.resets_at unless metered.nil?

        out, _err, ok = @executor.capture("gh", "api", "rate_limit")
        reset = ok ? JSON.parse(out).dig("resources", "graphql", "reset") : nil
        reset.is_a?(Integer) ? Time.at(reset).utc : Time.now + RATE_LIMIT_FALLBACK
      rescue JSON::ParserError
        Time.now + RATE_LIMIT_FALLBACK
      end

      # @param out [String] gh's stdout on a failed call
      # @return [Array<Hash>] the GraphQL errors it carries, none when it is not JSON
      sig { params(out: String).returns(T::Array[T::Hash[String, T.untyped]]) }
      def errors_in(out)
        parse(out)["errors"] || []
      rescue Error
        []
      end

      # @param out [String] gh's stdout
      # @return [Hash]
      # @raise [Error] when it is not a JSON object
      sig { params(out: String).returns(T::Hash[String, T.untyped]) }
      def parse(out)
        T.cast(JSON.parse(out), T::Hash[String, T.untyped])
      rescue JSON::ParserError, TypeError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # @param data [Hash] an issue object with NodeFields
      # @return [Node]
      sig { params(data: T::Hash[String, T.untyped]).returns(Node) }
      def to_node(data)
        ref = ref_of(data)
        blockers = every_node(data.fetch("blockedBy"), BLOCKERS_QUERY, ref, BLOCKERS_PATH)
        references = every_node(data.fetch("closedByPullRequestsReferences"), PULL_REQUESTS_QUERY, ref, PULL_REQUESTS_PATH)
        Node.new(
          ref: ref,
          title: data.fetch("title").to_s,
          body: Body.parse(data["body"].to_s, owner_repo: ref.owner_repo),
          closure: closure_of(data),
          labels: data.dig("labels", "nodes").map { |label| label.fetch("name").to_s },
          assignees: data.dig("assignees", "nodes").map { |user| user.fetch("login").to_s },
          blocked_by: blockers.compact.map { |blocker| ref_of(blocker) },
          pull_request: pull_request_of(ref, references),
          parent: data["parent"].nil? ? nil : ref_of(data.fetch("parent")),
          sub_issue_count: Integer(data.dig("subIssuesSummary", "total")),
          # A deleted account's issue has a null author: the ghost, whom
          # the provenance gate never trusts.
          author: data.dig("author", "login").to_s,
          updated_at: data["updatedAt"]&.to_s,
        )
      end

      # @param data [Hash] an object with `number` and `repository.nameWithOwner`
      # @return [IssueRef]
      sig { params(data: T::Hash[String, T.untyped]).returns(IssueRef) }
      def ref_of(data)
        IssueRef.new(owner_repo: data.dig("repository", "nameWithOwner").to_s, number: Integer(data.fetch("number")))
      end

      # @param data [Hash] an issue object
      # @return [Closure, nil] nil while open
      sig { params(data: T::Hash[String, T.untyped]).returns(T.nilable(Closure)) }
      def closure_of(data)
        return nil unless data.fetch("state") == "CLOSED"

        %w[NOT_PLANNED DUPLICATE].include?(data["stateReason"]) ? Closure::NotPlanned : Closure::Completed
      end

      # GitHub's `mergeable` enum as a PR's mergeability (dev#1180).
      MERGEABILITY = T.let(
        {
          "MERGEABLE" => PullRequest::Mergeability::Mergeable,
          "CONFLICTING" => PullRequest::Mergeability::Conflicting,
          "UNKNOWN" => PullRequest::Mergeability::Unknown,
        }.freeze,
        T::Hash[String, PullRequest::Mergeability],
      )

      # GitHub's `statusCheckRollup.state` as a PR's checks (dev#1180): a
      # null rollup is a commit with no checks at all, `none`. `EXPECTED`
      # is a required check nothing has reported yet — still running, as
      # far as the PR is concerned.
      CHECKS = T.let(
        {
          "SUCCESS" => PullRequest::Checks::Success,
          "FAILURE" => PullRequest::Checks::Failure,
          "ERROR" => PullRequest::Checks::Failure,
          "PENDING" => PullRequest::Checks::Pending,
          "EXPECTED" => PullRequest::Checks::Pending,
        }.freeze,
        T::Hash[String, PullRequest::Checks],
      )

      # @param ref [IssueRef] the node
      # @param references [Array<Hash>] the PRs referencing it for closing
      # @return [PullRequest, nil] the pass's PR: on the node's branch, else merged, else open
      sig { params(ref: IssueRef, references: T::Array[T::Hash[String, T.untyped]]).returns(T.nilable(PullRequest)) }
      def pull_request_of(ref, references)
        candidates = references.filter_map do |data|
          merged = data.fetch("merged") == true
          next unless merged || data.fetch("state") == "OPEN"

          pr_ref = ref_of(data)
          # A closed, unmerged PR is no mark, so its labels are never read on.
          labels = every_node(data.fetch("labels"), PULL_REQUEST_LABELS_QUERY, pr_ref, PULL_REQUEST_LABELS_PATH)
          PullRequest.new(
            url: data.fetch("url").to_s,
            ref: pr_ref,
            head: data.fetch("headRefName").to_s,
            title: data.fetch("title").to_s,
            merged: merged,
            mergeable: MERGEABILITY.fetch(data.fetch("mergeable").to_s),
            checks: checks_of(data),
            labels: labels.map { |label| label.fetch("name").to_s },
            patch_comment: WorkflowsPatch.pointed_comment(data["body"].to_s),
          )
        end
        chosen = candidates.find { |pr| pr.head.start_with?("#{Node::BRANCH_PREFIX}#{ref.number}-") } ||
          candidates.find(&:merged?) || candidates.first
        chosen && !chosen.merged? && chosen.standing.reworkable? ? with_rework_facts(chosen) : chosen
      end

      # The PR with what the `rework` derivation reads (dev#1338): the
      # head commit — its author as git recorded it, the login GitHub
      # ties to it, its message — and the driver's count comment among
      # the PR's comments, if one.
      #
      # @param pull_request [PullRequest] an open 💥 or ❌ PR
      # @return [PullRequest]
      # @raise [Store::UnreadableError] a PR that resolves to nothing, or one with no commit
      # @raise [KeyError, TypeError] an answer of another shape
      sig { params(pull_request: PullRequest).returns(PullRequest) }
      def with_rework_facts(pull_request)
        data = graphql(REWORK_QUERY, variables(pull_request.ref)).dig("repository", "pullRequest")
        raise Store::UnreadableError, "#{pull_request.url} cannot be read" if data.nil?

        commit = data.dig("commits", "nodes", 0, "commit")
        raise Store::UnreadableError, "#{pull_request.url} has no commit on its head" if commit.nil?

        comments = data.dig("comments", "nodes").map do |comment|
          Issues::Comment.new(id: Integer(comment.fetch("databaseId")), url: comment.fetch("url").to_s, body: comment.fetch("body").to_s)
        end
        author = commit.fetch("author")
        pull_request.with_rework_facts(
          head_commit: HeadCommit.of(
            login: author.dig("user", "login")&.to_s, name: author.fetch("name").to_s, email: author.fetch("email").to_s,
            message: commit.fetch("message").to_s,
          ),
          rework: ReworkCount.find(comments),
        )
      end

      # @param data [Hash] a PR object with `commits(last: 1)`
      # @return [PullRequest::Checks] the head commit's rollup; `none` without one
      sig { params(data: T::Hash[String, T.untyped]).returns(PullRequest::Checks) }
      def checks_of(data)
        head_commit = data.dig("commits", "nodes", 0, "commit")
        rollup = head_commit.nil? ? nil : head_commit["statusCheckRollup"]
        return PullRequest::Checks::None if rollup.nil?

        CHECKS.fetch(rollup.fetch("state").to_s)
      end
    end
  end
end

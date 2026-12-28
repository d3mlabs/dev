# typed: strict
# frozen_string_literal: true

require "json"
require_relative "body"
require_relative "closure"
require_relative "command_line"
require_relative "issue_ref"
require_relative "node"
require_relative "plan"
require_relative "pull_request"
require_relative "store"
require_relative "workflows_patch"

module Dev
  module Plan
    # The Store over GitHub, through the authenticated `gh` CLI's GraphQL
    # endpoint: one query loads a plan whole — the issue, its sub-issues,
    # each one's labels, assignees, parent, `blockedBy` edges, sub-issue
    # count and the PRs that reference it for closing. The query rides
    # stdin (`--input -`) so a body never hits argv.
    #
    # The PR a node's pass left is read from the issue's closing
    # references: the one on the node's `ai/<n>-…` branch when there is
    # one, else a merged one, else an open one; a closed, unmerged PR is no
    # mark. A closed issue with no state reason (GitHub's older closures)
    # reads as completed; a duplicate as not planned.
    class GitHubStore < Store
      extend T::Sig

      # gh failed for a reason other than the issue being unreadable.
      class Error < RuntimeError; end

      # A plan larger than one page of the query: the store refuses rather
      # than returning part of a plan.
      class TooLargeError < RuntimeError; end

      PAGE = 100
      UNREADABLE_TYPES = T.let(%w[NOT_FOUND FORBIDDEN].freeze, T::Array[String])
      # How gh says the hour's GraphQL budget is spent: the error type
      # when the query ran, the stderr line when gh refused before it did.
      RATE_LIMITED_TYPE = "RATE_LIMITED"
      RATE_LIMITED_TEXT = "API rate limit exceeded"
      # Seconds a rate-limited read is held when the reset cannot be read.
      RATE_LIMIT_FALLBACK = 60

      NODE_FIELDS = T.let(<<~GRAPHQL.freeze, String)
        fragment NodeFields on Issue {
          number title body state stateReason updatedAt
          author { login }
          repository { nameWithOwner }
          labels(first: 50) { nodes { name } }
          assignees(first: 20) { nodes { login } }
          parent { number repository { nameWithOwner } }
          subIssuesSummary { total }
          blockedBy(first: #{PAGE}) { pageInfo { hasNextPage } nodes { number repository { nameWithOwner } } }
          closedByPullRequestsReferences(first: 20, includeClosedPrs: true) {
            nodes {
              number title url body merged state headRefName mergeable
              repository { nameWithOwner }
              labels(first: 20) { nodes { name } }
              commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
            }
          }
        }
      GRAPHQL

      PLAN_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            issue(number: $number) {
              ...NodeFields
              subIssues(first: #{PAGE}) { pageInfo { hasNextPage } nodes { ...NodeFields } }
            }
          }
        }
        #{NODE_FIELDS}
      GRAPHQL

      OPEN_PLANS_QUERY = T.let(<<~GRAPHQL.freeze, String)
        query($owner: String!, $name: String!, $after: String) {
          repository(owner: $owner, name: $name) {
            issues(states: OPEN, first: #{PAGE}, after: $after, orderBy: { field: CREATED_AT, direction: ASC }) {
              pageInfo { hasNextPage endCursor }
              nodes { number parent { number } }
            }
          }
        }
      GRAPHQL

      # @param executor [CommandLine] the CLI boundary (injectable for tests)
      sig { params(executor: CommandLine).void }
      def initialize(executor: CommandLine.new)
        super()
        @executor = executor
      end

      sig { override.params(ref: IssueRef).returns(Plan) }
      def fetch(ref)
        owner, name = ref.owner_repo.split("/", 2)
        data = graphql(PLAN_QUERY, { "owner" => owner, "name" => name, "number" => ref.number })
        issue = data.dig("repository", "issue")
        raise Store::UnreadableError, "#{ref} cannot be read" if issue.nil?

        sub_issues = issue.fetch("subIssues")
        raise TooLargeError, "#{ref} has more than #{PAGE} sub-issues" if sub_issues.dig("pageInfo", "hasNextPage")

        Plan.new(root: to_node(issue), nodes: sub_issues.fetch("nodes").map { |data| to_node(data) })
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

      # Run one query; the `data` object back.
      #
      # @param query [String]
      # @param variables [Hash]
      # @return [Hash]
      # @raise [Store::UnreadableError] a NOT_FOUND or FORBIDDEN error
      # @raise [Error] any other gh failure
      sig { params(query: String, variables: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def graphql(query, variables)
        payload = JSON.generate({ "query" => query, "variables" => variables })
        out, err, ok = @executor.capture("gh", "api", "graphql", "--input", "-", stdin: payload)
        refuse(out, err) unless ok

        parse(out).fetch("data")
      rescue KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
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

      # When GraphQL's budget is whole again, as the REST `rate_limit`
      # resource says — a read that costs no GraphQL point; a minute
      # from now when it cannot be read either.
      #
      # @return [Time]
      sig { returns(Time) }
      def rate_limit_reset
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
      # @raise [TooLargeError] more blockers than one page
      sig { params(data: T::Hash[String, T.untyped]).returns(Node) }
      def to_node(data)
        ref = ref_of(data)
        raise TooLargeError, "#{ref} has more than #{PAGE} blockers" if data.dig("blockedBy", "pageInfo", "hasNextPage")

        Node.new(
          ref: ref,
          title: data.fetch("title").to_s,
          body: Body.parse(data["body"].to_s, owner_repo: ref.owner_repo),
          closure: closure_of(data),
          labels: data.dig("labels", "nodes").map { |label| label.fetch("name").to_s },
          assignees: data.dig("assignees", "nodes").map { |user| user.fetch("login").to_s },
          blocked_by: data.dig("blockedBy", "nodes").compact.map { |blocker| ref_of(blocker) },
          pull_request: pull_request_of(ref, data.dig("closedByPullRequestsReferences", "nodes")),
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

          PullRequest.new(
            url: data.fetch("url").to_s,
            ref: ref_of(data),
            head: data.fetch("headRefName").to_s,
            title: data.fetch("title").to_s,
            merged: merged,
            mergeable: MERGEABILITY.fetch(data.fetch("mergeable").to_s),
            checks: checks_of(data),
            labels: data.dig("labels", "nodes").map { |label| label.fetch("name").to_s },
            patch_comment: WorkflowsPatch.pointed_comment(data["body"].to_s),
          )
        end
        candidates.find { |pr| pr.head.start_with?("#{Node::BRANCH_PREFIX}#{ref.number}-") } ||
          candidates.find(&:merged?) || candidates.first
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

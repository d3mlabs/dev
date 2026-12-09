# typed: strict
# frozen_string_literal: true

require "json"

module Dev
  module Plan
    # GitHub Issues API access for plan sync, via the authenticated `gh` CLI
    # (the same boundary the rest of dev uses — no extra token management).
    # JSON payloads go through `--input -` so bodies never hit argv.
    class GithubIssues
      extend T::Sig

      class Error < RuntimeError; end

      Issue = Struct.new(:number, :title, :body, :updated_at, :html_url, keyword_init: true)

      # @param executor [Dev::Plan::Executor] CLI boundary (injectable for tests)
      sig { params(executor: T.untyped).void }
      def initialize(executor: Executor.new)
        @executor = executor
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Issue]
      # @raise [Error] when the issue can't be fetched
      sig { params(owner_repo: String, number: Integer).returns(Issue) }
      def get(owner_repo, number)
        out = gh_api("repos/#{owner_repo}/issues/#{number}")
        parse_issue(out)
      end

      # @param owner_repo [String] "owner/repo"
      # @param title [String]
      # @param body [String]
      # @return [Issue] the created issue
      # @raise [Error] when creation fails
      sig { params(owner_repo: String, title: String, body: String).returns(Issue) }
      def create(owner_repo, title:, body:)
        payload = JSON.generate({ title: title, body: body })
        out = gh_api("repos/#{owner_repo}/issues", method: "POST", input: payload)
        parse_issue(out)
      end

      # PATCH the issue body (and optionally title). Returns the updated issue,
      # whose `updated_at` is what the caller records as the new sync point.
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param body [String]
      # @param title [String, nil] new title, or nil to leave unchanged
      # @return [Issue]
      # @raise [Error] when the update fails
      sig do
        params(
          owner_repo: String,
          number: Integer,
          body: String,
          title: T.nilable(String),
        ).returns(Issue)
      end
      def update(owner_repo, number, body:, title: nil)
        fields = { body: body }
        fields[:title] = title if title
        out = gh_api("repos/#{owner_repo}/issues/#{number}", method: "PATCH", input: JSON.generate(fields))
        parse_issue(out)
      end

      # The issue's native sub-issues, with what `dev plan pull` renders: state,
      # assignees, and the blocked-by edges of each open one that has any
      # (the list's `issue_dependencies_summary` says which, so the edges
      # are one call per blocked sub-issue, none otherwise).
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Array<Dev::Plan::SubIssues::Entry>] GitHub's order
      # @raise [Error] when the list can't be fetched
      sig { params(owner_repo: String, number: Integer).returns(T::Array[SubIssues::Entry]) }
      def sub_issues(owner_repo, number)
        gh_api_list("repos/#{owner_repo}/issues/#{number}/sub_issues").map { |data| to_entry(data) }
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Array<String>] "owner/repo#n" of each issue blocking this one
      sig { params(owner_repo: String, number: Integer).returns(T::Array[String]) }
      def blocked_by(owner_repo, number)
        gh_api_list("repos/#{owner_repo}/issues/#{number}/dependencies/blocked_by").map do |data|
          repo, blocking_number = repo_and_number(data)
          "#{repo}##{blocking_number}"
        end
      rescue KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Fetch a file's raw content from a repo's default branch — the same gh
      # boundary, used for org-plan template resolution. Absence and
      # unreachability both mean "no repo template here": the caller falls
      # back to dev's bundle, so this never raises.
      #
      # @param owner_repo [String] "owner/repo"
      # @param path [String] file path inside the repo
      # @return [String, nil] the file content, or nil when unavailable
      sig { params(owner_repo: String, path: String).returns(T.nilable(String)) }
      def repo_file(owner_repo, path)
        out, _err, ok = @executor.capture(
          "gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/#{owner_repo}/contents/#{path}"
        )
        ok ? out : nil
      end

      private

      # @param path [String] API path
      # @param method [String, nil] HTTP method (nil = GET)
      # @param input [String, nil] JSON payload piped to stdin
      # @return [String] response body
      # @raise [Error] on any gh failure, with an actionable message
      sig { params(path: String, method: T.nilable(String), input: T.nilable(String)).returns(String) }
      def gh_api(path, method: nil, input: nil)
        argv = ["gh", "api"]
        argv += ["-X", method] if method
        argv += ["--input", "-"] if input
        argv << path
        out, err, ok = @executor.capture(*argv, stdin: input)
        return out if ok

        raise Error, "gh CLI not found — install it with: brew install gh" if err.include?("No such file")
        raise Error, "gh is not authenticated — run: gh auth login" if err.include?("gh auth login")

        raise Error, "gh api #{path} failed: #{err.strip}"
      end

      # Every element of a paginated list endpoint, across pages.
      #
      # @param path [String] API path, without a page size
      # @return [Array<Hash>] the elements, page order
      # @raise [Error] on any gh failure
      sig { params(path: String).returns(T::Array[T::Hash[String, T.untyped]]) }
      def gh_api_list(path)
        argv = ["gh", "api", "--paginate", "--slurp", "#{path}?per_page=100"]
        out, err, ok = @executor.capture(*argv)
        raise Error, "gh api #{path} failed: #{err.strip}" unless ok
        return [] if out.strip.empty?

        T.cast(JSON.parse(out), T::Array[T::Array[T::Hash[String, T.untyped]]]).flatten(1)
      rescue JSON::ParserError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # @param data [Hash] a sub-issue object from the list endpoint
      # @return [Dev::Plan::SubIssues::Entry]
      # @raise [Error] when the object lacks a field the render needs
      sig { params(data: T::Hash[String, T.untyped]).returns(SubIssues::Entry) }
      def to_entry(data)
        repo, sub_number = repo_and_number(data)
        state = data.fetch("state").to_s
        blocked = data.dig("issue_dependencies_summary", "blocked_by").to_i.positive?
        SubIssues::Entry.new(
          ref: "#{repo}##{sub_number}",
          title: data.fetch("title").to_s,
          state: state,
          assignees: (data["assignees"] || []).map { |user| user.fetch("login").to_s },
          blocked_by: blocked && state == "open" ? blocked_by(repo, sub_number) : [],
        )
      rescue KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # @param data [Hash] an issue object
      # @return [Array(String, Integer)] its "owner/repo" and number —
      #   sub-issues may live in another repo than their parent
      # @raise [KeyError] when the object lacks either field
      sig { params(data: T::Hash[String, T.untyped]).returns([String, Integer]) }
      def repo_and_number(data)
        [data.fetch("repository_url").to_s.split("/repos/").fetch(-1), Integer(data.fetch("number"))]
      end

      # @param json [String]
      # @return [Issue]
      sig { params(json: String).returns(Issue) }
      def parse_issue(json)
        data = JSON.parse(json)
        Issue.new(
          number: data.fetch("number"),
          title: data.fetch("title"),
          body: data["body"] || "",
          updated_at: data.fetch("updated_at"),
          html_url: data.fetch("html_url"),
        )
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end
    end
  end
end

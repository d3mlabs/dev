# typed: strict
# frozen_string_literal: true

require "json"
require_relative "issues"

module Dev
  module Plan
    # The `Plan::Issues` adapter over GitHub: every write and read goes
    # through the authenticated `gh` CLI (the same boundary the rest of dev
    # uses — no extra token management). JSON payloads go through
    # `--input -` so bodies never hit argv.
    class GithubIssues < Issues
      extend T::Sig

      # gh failed, or answered something this adapter cannot read: the
      # port's error, so a verb rescues one class whatever stands behind it.
      class Error < Issues::Error; end

      # @param executor [Dev::Plan::CommandLine] CLI boundary (injectable for tests)
      sig { params(executor: T.untyped).void }
      def initialize(executor: CommandLine.new)
        super()
        @executor = executor
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Issue]
      # @raise [Error] when the issue can't be fetched
      sig { override.params(owner_repo: String, number: Integer).returns(Issue) }
      def get(owner_repo, number)
        out = gh_api("repos/#{owner_repo}/issues/#{number}")
        parse_issue(out)
      end

      # @param owner_repo [String] "owner/repo"
      # @param title [String]
      # @param body [String]
      # @return [Issue] the created issue
      # @raise [Error] when creation fails
      sig { override.params(owner_repo: String, title: String, body: String).returns(Issue) }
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
        override.params(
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
      sig { override.params(owner_repo: String, number: Integer).returns(T::Array[SubIssues::Entry]) }
      def sub_issues(owner_repo, number)
        gh_api_list("repos/#{owner_repo}/issues/#{number}/sub_issues").map { |data| to_entry(data) }
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Array<String>] "owner/repo#n" of each issue blocking this one
      sig { override.params(owner_repo: String, number: Integer).returns(T::Array[String]) }
      def blocked_by(owner_repo, number)
        gh_api_list("repos/#{owner_repo}/issues/#{number}/dependencies/blocked_by").map do |data|
          repo, blocking_number = repo_and_number(data)
          "#{repo}##{blocking_number}"
        end
      rescue KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Make `sub_issue_id` a native sub-issue of `parent`. The endpoint is the
      # parent's, in the parent's repo: a sub-issue may live elsewhere.
      #
      # @param parent [Dev::Plan::IssueRef] the plan to place it under
      # @param sub_issue_id [Integer] the child's numeric id (Issue#id)
      # @return [void]
      # @raise [Error] when the write fails
      sig { override.params(parent: IssueRef, sub_issue_id: Integer).void }
      def add_sub_issue(parent, sub_issue_id:)
        payload = JSON.generate({ sub_issue_id: sub_issue_id })
        gh_api("repos/#{parent.owner_repo}/issues/#{parent.number}/sub_issues", method: "POST", input: payload)
      end

      # Put `parent`'s native sub-issue list in this order, so it reads as
      # `graph` does: the priority endpoint moves one sub-issue at a time,
      # to after the one before it. A list already in order is left alone;
      # the list is read back and the order is the verdict.
      #
      # @param parent [Dev::Plan::IssueRef] the plan
      # @param refs [Array<Dev::Plan::IssueRef>] its sub-issues, in the order wanted
      # @return [void]
      # @raise [Error] when a ref is not a sub-issue, a write fails, or the read-back disagrees
      sig { override.params(parent: IssueRef, refs: T::Array[IssueRef]).void }
      def reorder_sub_issues(parent, refs)
        path = "repos/#{parent.owner_repo}/issues/#{parent.number}/sub_issues"
        ids = sub_issue_ids(path)
        missing = refs.reject { |ref| ids.key?(ref.to_s) }
        raise Error, "#{missing.join(", ")} are not sub-issues of #{parent}" unless missing.empty?
        return if ids.keys.select { |key| refs.map(&:to_s).include?(key) } == refs.map(&:to_s)

        refs.each_cons(2) do |before, ref|
          payload = JSON.generate({ sub_issue_id: ids.fetch(ref.to_s), after_id: ids.fetch(before.to_s) })
          gh_api("#{path}/priority", method: "PATCH", input: payload)
        end
        read_back = sub_issue_ids(path).keys.select { |key| refs.map(&:to_s).include?(key) }
        raise Error, "#{parent}'s sub-issues read back as #{read_back.join(", ")}, not the order written" unless read_back == refs.map(&:to_s)
      end

      # Assign a login to an issue beside its assignees. GitHub answers
      # the issue after the write, and silently leaves out a login it
      # cannot assign (no repo access), so the assignees read back are
      # the verdict.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param login [String]
      # @return [Array<String>] the issue's assignees, read back
      # @raise [AssigneeUnchangedError] the login is not among the assignees read back: not assignable
      # @raise [Error] when the write fails
      sig { override.params(ref: IssueRef, login: String).returns(T::Array[String]) }
      def assign(ref, login)
        assignees = write_assignees(ref, login, method: "POST")
        raise AssigneeUnchangedError, "#{login} could not be assigned to #{ref}: not among its assignees after the write" unless assignees.include?(login)

        assignees
      end

      # Take one login off an issue's assignees. The assignees read back
      # are the verdict, as for `assign`.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param login [String]
      # @return [Array<String>] the issue's assignees, read back
      # @raise [AssigneeUnchangedError] the login is still among the assignees read back
      # @raise [Error] when the write fails
      sig { override.params(ref: IssueRef, login: String).returns(T::Array[String]) }
      def unassign(ref, login)
        assignees = write_assignees(ref, login, method: "DELETE")
        raise AssigneeUnchangedError, "#{login} could not be unassigned from #{ref}: still among its assignees after the write" if assignees.include?(login)

        assignees
      end

      # Record that `issue` is blocked by `blocker` — the edge `/build --split`
      # walks and `dev plan pull` renders. The endpoint wants the blocker's
      # numeric id, so the blocker is fetched first.
      #
      # @param issue [Dev::Plan::IssueRef] the issue that waits
      # @param blocker [Dev::Plan::IssueRef] the issue it waits on
      # @return [void]
      # @raise [Error] when the blocker can't be fetched or carries no id, or the write fails
      sig { override.params(issue: IssueRef, blocker: IssueRef).void }
      def add_blocked_by(issue, blocker)
        blocker_id = get(blocker.owner_repo, blocker.number).id
        raise Error, "unexpected gh api response: #{blocker} has no id" if blocker_id.nil?

        payload = JSON.generate({ issue_id: blocker_id })
        gh_api("repos/#{issue.owner_repo}/issues/#{issue.number}/dependencies/blocked_by", method: "POST", input: payload)
      end

      # Leave a comment on an issue — a node's start mark, the agent's
      # reason under a completed closure.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param body [String] the comment's markdown
      # @return [Comment] the comment as read back from the response
      # @raise [Error] when the write fails or the response carries no id or URL
      sig { override.params(ref: IssueRef, body: String).returns(Comment) }
      def comment(ref, body)
        out = gh_api("repos/#{ref.owner_repo}/issues/#{ref.number}/comments", method: "POST", input: JSON.generate({ body: body }))
        to_comment(T.cast(JSON.parse(out), T::Hash[String, T.untyped]))
      rescue JSON::ParserError, KeyError, TypeError, ArgumentError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # The issue's comments, oldest first — where `apply-workflows` finds
      # the pass's comment holding the workflow patch (dev#1181).
      #
      # @param ref [Dev::Plan::IssueRef]
      # @return [Array<Comment>]
      # @raise [Error] when the list can't be fetched or an element lacks a field
      sig { override.params(ref: IssueRef).returns(T::Array[Comment]) }
      def comments(ref)
        gh_api_list("repos/#{ref.owner_repo}/issues/#{ref.number}/comments").map { |data| to_comment(data) }
      rescue KeyError, TypeError, ArgumentError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Replace a comment's body — a node's ⏳ start comment edited into
      # its terminal mark. The body is read back from the response and is
      # the verdict: a comment deleted meanwhile is a failed write (GitHub
      # answers 404), never a silent no-op.
      #
      # @param ref [Dev::Plan::IssueRef] the issue the comment is on
      # @param id [Integer] the comment's id (Comment#id)
      # @param body [String] the comment's new markdown
      # @return [void]
      # @raise [Error] when the write fails or the body read back is not the one written
      sig { override.params(ref: IssueRef, id: Integer, body: String).void }
      def edit_comment(ref, id, body)
        out = gh_api("repos/#{ref.owner_repo}/issues/comments/#{id}", method: "PATCH", input: JSON.generate({ body: body }))
        read_back = T.cast(JSON.parse(out), T::Hash[String, T.untyped]).fetch("body").to_s
        raise Error, "comment #{id} on #{ref} read back with a body other than the one written" unless read_back == body
      rescue JSON::ParserError, KeyError, TypeError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Close an issue as completed — the mark a node's pass leaves when
      # the agent stated the node's work already exists without a change
      # (dev#1244, the pass's second end; plans#104, *every node outcome
      # leaves a durable mark*).
      #
      # @param ref [Dev::Plan::IssueRef]
      # @return [void]
      # @raise [Error] when the write fails
      sig { override.params(ref: IssueRef).void }
      def close_completed(ref)
        payload = JSON.generate({ state: "closed", state_reason: "completed" })
        gh_api("repos/#{ref.owner_repo}/issues/#{ref.number}", method: "PATCH", input: payload)
      end

      # The issue's labels, by name — what `hold`/`resume` and the build's
      # lift read before they act.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @return [Array<String>]
      # @raise [Error] when the list can't be fetched
      sig { override.params(ref: IssueRef).returns(T::Array[String]) }
      def labels(ref)
        gh_api_list("repos/#{ref.owner_repo}/issues/#{ref.number}/labels").map { |data| data.fetch("name").to_s }
      rescue KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # Put labels on an issue (a `held` at creation, a `hold`). GitHub
      # creates a label the repo lacks; the response is the issue's labels
      # after the write, the readback the caller judges by.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param labels [Array<String>]
      # @return [Array<String>] the issue's labels, read back
      # @raise [Error] when the write fails
      sig { override.params(ref: IssueRef, labels: T::Array[String]).returns(T::Array[String]) }
      def add_labels(ref, labels)
        out = gh_api("repos/#{ref.owner_repo}/issues/#{ref.number}/labels", method: "POST", input: JSON.generate({ labels: labels }))
        label_names(out)
      end

      # Take one label off an issue (a `resume`, the build's lift). The
      # response is the issue's labels after the write.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param label [String]
      # @return [Array<String>] the issue's labels, read back
      # @raise [Error] when the write fails, the label not being on the issue included
      sig { override.params(ref: IssueRef, label: String).returns(T::Array[String]) }
      def remove_label(ref, label)
        out = gh_api("repos/#{ref.owner_repo}/issues/#{ref.number}/labels/#{label}", method: "DELETE")
        label_names(out)
      end

      # A login's permission on a repo — what the provenance gate reads.
      #
      # @param owner_repo [String] "owner/repo"
      # @param login [String]
      # @return [String] `admin`, `write`, `read` or `none`
      # @raise [Error] when the lookup fails (a login that is no collaborator included)
      sig { override.params(owner_repo: String, login: String).returns(String) }
      def collaborator_permission(owner_repo, login)
        out = gh_api("repos/#{owner_repo}/collaborators/#{login}/permission")
        JSON.parse(out).fetch("permission").to_s
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # The login `gh` is authenticated as — the requester of a `--local`
      # pass, where no driver passed one.
      #
      # @return [String]
      # @raise [Error] when the lookup fails
      sig { override.returns(String) }
      def viewer_login
        JSON.parse(gh_api("user")).fetch("login").to_s
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # The repo's default branch — the base of a PR from a node with no
      # dependency PR to stack on.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [String]
      # @raise [Error] when the repo can't be read
      sig { override.params(owner_repo: String).returns(String) }
      def default_branch(owner_repo)
        JSON.parse(gh_api("repos/#{owner_repo}")).fetch("default_branch").to_s
      rescue JSON::ParserError, KeyError => e
        raise Error, "unexpected gh api response: #{e.message}"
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

      # @param path [String] a parent's sub-issues endpoint
      # @return [Hash{String => Integer}] each sub-issue's numeric id by "owner/repo#n", in list order
      # @raise [Error] when an element lacks a field
      sig { params(path: String).returns(T::Hash[String, Integer]) }
      def sub_issue_ids(path)
        gh_api_list(path).to_h do |data|
          repo, number = repo_and_number(data)
          ["#{repo}##{number}", Integer(data.fetch("id"))]
        end
      rescue KeyError, TypeError, ArgumentError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # @param data [Hash] a comment object as the comments endpoints answer
      # @return [Comment]
      # @raise [KeyError, TypeError, ArgumentError] when the object lacks a field
      sig { params(data: T::Hash[String, T.untyped]).returns(Comment) }
      def to_comment(data)
        Comment.new(id: Integer(data.fetch("id")), url: data.fetch("html_url").to_s, body: data["body"].to_s)
      end

      # @param json [String] a labels array as the labels endpoints answer
      # @return [Array<String>] the names
      # @raise [Error] when the response is not a labels array
      sig { params(json: String).returns(T::Array[String]) }
      def label_names(json)
        T.cast(JSON.parse(json), T::Array[T::Hash[String, T.untyped]]).map { |label| label.fetch("name").to_s }
      rescue JSON::ParserError, KeyError, TypeError, NoMethodError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # One write to the issue's assignees endpoint — a POST adds, a
      # DELETE removes — answered with the assignees of the issue GitHub
      # returns after it.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param login [String]
      # @param method [String] `POST` or `DELETE`
      # @return [Array<String>] the issue's assignees, read back
      # @raise [Error] when the write fails or the response is not an issue
      sig { params(ref: IssueRef, login: String, method: String).returns(T::Array[String]) }
      def write_assignees(ref, login, method:)
        out = gh_api("repos/#{ref.owner_repo}/issues/#{ref.number}/assignees", method: method, input: JSON.generate({ assignees: [login] }))
        T.cast(JSON.parse(out), T::Hash[String, T.untyped]).fetch("assignees").map { |user| user.fetch("login").to_s }
      rescue JSON::ParserError, KeyError, TypeError, NoMethodError => e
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
          id: data["id"],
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

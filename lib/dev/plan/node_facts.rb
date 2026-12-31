# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "closure"
require_relative "head_commit"
require_relative "issue_ref"
require_relative "node"
require_relative "pull_request"
require_relative "rework_count"

module Dev
  module Plan
    # What the store read of one issue, apart from its body: the facts a
    # `Node` is made of — its title, closure, labels, assignees, edges,
    # parent, the PR its pass left, its author and `updated_at` — plus the
    # refs of its sub-issues and the instant they were read (plans#137,
    # *the pulled plan file is the one local shape; its header is the
    # store's*). `pull` writes them into the plan file's header under
    # `store:`; `LocalStore` reads them back and puts the file's body
    # under them to make the node again.
    class NodeFacts
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The `store:` mapping is not in the shape dev writes: a key missing,
      # a value of another kind, a ref or an enum nothing can read.
      class MalformedError < ArgumentError; end

      # How an open issue and a closed one are named under `state:`.
      OPEN_STATE = "open"
      CLOSED_STATE = "closed"
      # How a PR's `state:` reads: merged, or still open — a closed,
      # unmerged PR is never a node's mark.
      MERGED_PR_STATE = "merged"
      OPEN_PR_STATE = "open"

      # @return [String] when the store read the issue (ISO 8601, UTC)
      sig { returns(String) }
      attr_reader :read_at

      sig { returns(String) }
      attr_reader :title

      # @return [Closure, nil] how the issue was closed; nil while open
      sig { returns(T.nilable(Closure)) }
      attr_reader :closure

      sig { returns(T::Array[String]) }
      attr_reader :labels

      sig { returns(T::Array[String]) }
      attr_reader :assignees

      # @return [Array<IssueRef>] the issues this one waits on
      sig { returns(T::Array[IssueRef]) }
      attr_reader :blocked_by

      # @return [IssueRef, nil] the plan this issue is a sub-issue of
      sig { returns(T.nilable(IssueRef)) }
      attr_reader :parent

      # @return [Array<IssueRef>] its sub-issues, GitHub's order
      sig { returns(T::Array[IssueRef]) }
      attr_reader :sub_issues

      sig { returns(T.nilable(PullRequest)) }
      attr_reader :pull_request

      # @return [String] the login that wrote the body; "" for a deleted account
      sig { returns(String) }
      attr_reader :author

      # @return [String, nil] GitHub's `updated_at`; nil from a store that does not carry it
      sig { returns(T.nilable(String)) }
      attr_reader :updated_at

      # @param read_at [String] when the store read the issue
      # @param title [String]
      # @param closure [Closure, nil]
      # @param labels [Array<String>]
      # @param assignees [Array<String>] logins
      # @param blocked_by [Array<IssueRef>]
      # @param parent [IssueRef, nil]
      # @param sub_issues [Array<IssueRef>]
      # @param pull_request [PullRequest, nil]
      # @param author [String]
      # @param updated_at [String, nil]
      sig do
        params(
          read_at: String,
          title: String,
          closure: T.nilable(Closure),
          labels: T::Array[String],
          assignees: T::Array[String],
          blocked_by: T::Array[IssueRef],
          parent: T.nilable(IssueRef),
          sub_issues: T::Array[IssueRef],
          pull_request: T.nilable(PullRequest),
          author: String,
          updated_at: T.nilable(String),
        ).void
      end
      def initialize(read_at:, title:, closure:, labels:, assignees:, blocked_by:, parent:, sub_issues:, pull_request:,
        author:, updated_at:)
        @read_at = read_at
        @title = title
        @closure = closure
        @labels = labels
        @assignees = assignees
        @blocked_by = blocked_by
        @parent = parent
        @sub_issues = sub_issues
        @pull_request = pull_request
        @author = author
        @updated_at = updated_at
      end

      class << self
        extend T::Sig

        # The facts of a node as a store read it, with the sub-issues the
        # plan it heads lists.
        #
        # @param node [Node] the root a `fetch` answered, or a leaf
        # @param sub_issues [Array<IssueRef>] the plan's nodes; none for a leaf
        # @param read_at [String] when the store was read
        # @return [NodeFacts]
        sig { params(node: Node, sub_issues: T::Array[IssueRef], read_at: String).returns(NodeFacts) }
        def of(node, sub_issues:, read_at:)
          new(
            read_at: read_at,
            title: node.title,
            closure: node.closure,
            labels: node.labels,
            assignees: node.assignees,
            blocked_by: node.blocked_by,
            parent: node.parent,
            sub_issues: sub_issues,
            pull_request: node.pull_request,
            author: node.author,
            updated_at: node.updated_at,
          )
        end

        # The facts back from the `store:` mapping as the header's YAML
        # read it.
        #
        # @param hash [Hash] the mapping `to_h` wrote
        # @return [NodeFacts]
        # @raise [MalformedError] on a mapping of another shape
        sig { params(hash: T::Hash[String, T.untyped]).returns(NodeFacts) }
        def from_h(hash)
          pull_request = hash.fetch("pull_request")
          new(
            read_at: hash.fetch("read_at").to_s,
            title: hash.fetch("title").to_s,
            closure: closure_of(hash.fetch("state").to_s, hash.fetch("state_reason")),
            labels: strings(hash.fetch("labels")),
            assignees: strings(hash.fetch("assignees")),
            blocked_by: strings(hash.fetch("blocked_by")).map { |text| ref_of(text) },
            parent: hash.fetch("parent").nil? ? nil : ref_of(hash.fetch("parent").to_s),
            sub_issues: strings(hash.fetch("sub_issues")).map { |text| ref_of(text) },
            pull_request: pull_request.nil? ? nil : pull_request_of(pull_request),
            author: hash.fetch("author").to_s,
            updated_at: hash.fetch("updated_at")&.to_s,
          )
        rescue KeyError, TypeError, ArgumentError, IssueRef::MalformedError => e
          raise MalformedError, "store: block is not in the shape dev writes: #{e.message}"
        end

        private

        # @param state [String] `open` or `closed`
        # @param reason [Object] the closure's name when closed, null when open
        # @return [Closure, nil]
        # @raise [MalformedError] a state dev does not write, or a closed issue without its reason
        sig { params(state: String, reason: T.untyped).returns(T.nilable(Closure)) }
        def closure_of(state, reason)
          case state
          when OPEN_STATE then nil
          when CLOSED_STATE then Closure.deserialize(reason.to_s)
          else raise MalformedError, "state #{state.inspect} is neither #{OPEN_STATE} nor #{CLOSED_STATE}"
          end
        end

        # @param hash [Hash] the `pull_request` mapping
        # @return [PullRequest]
        # @raise [KeyError, TypeError, IssueRef::MalformedError] a mapping of another shape
        sig { params(hash: T.untyped).returns(PullRequest) }
        def pull_request_of(hash)
          raise TypeError, "pull_request is not a mapping" unless hash.is_a?(Hash)

          PullRequest.new(
            url: hash.fetch("url").to_s,
            ref: ref_of(hash.fetch("ref").to_s),
            head: hash.fetch("head").to_s,
            title: hash.fetch("title").to_s,
            merged: hash.fetch("merged") == true,
            mergeable: PullRequest::Mergeability.deserialize(hash.fetch("mergeable").to_s),
            checks: PullRequest::Checks.deserialize(hash.fetch("checks").to_s),
            labels: strings(hash.fetch("labels")),
            patch_comment: hash.fetch("patch_comment")&.to_s,
            # A block a dev before dev#1338 wrote has neither key: not read.
            head_commit: hash["head_commit"].nil? ? nil : head_commit_of(hash.fetch("head_commit")),
            rework: hash["rework"].nil? ? nil : rework_count_of(hash.fetch("rework")),
          )
        end

        # @param hash [Hash] the `head_commit` mapping
        # @return [HeadCommit]
        # @raise [KeyError, TypeError] a mapping of another shape
        sig { params(hash: T.untyped).returns(HeadCommit) }
        def head_commit_of(hash)
          raise TypeError, "head_commit is not a mapping" unless hash.is_a?(Hash)

          HeadCommit.from_h(hash)
        end

        # @param hash [Hash] the `rework` mapping
        # @return [ReworkCount]
        # @raise [KeyError, TypeError, ArgumentError] a mapping of another shape
        sig { params(hash: T.untyped).returns(ReworkCount) }
        def rework_count_of(hash)
          raise TypeError, "rework is not a mapping" unless hash.is_a?(Hash)

          ReworkCount.from_h(hash)
        end

        # @param value [Object] what YAML read under a list key
        # @return [Array<String>]
        # @raise [TypeError] when it is not a list
        sig { params(value: T.untyped).returns(T::Array[String]) }
        def strings(value)
          raise TypeError, "#{value.inspect} is not a list" unless value.is_a?(Array)

          value.map(&:to_s)
        end

        # A ref as the header writes it, `owner/repo#n` always: the file
        # stands in no repo, so a bare number has nothing to expand under.
        #
        # @param text [String]
        # @return [IssueRef]
        # @raise [IssueRef::MalformedError] a ref in any other form
        sig { params(text: String).returns(IssueRef) }
        def ref_of(text)
          match = IssueRef::QUALIFIED.match(text)
          raise IssueRef::MalformedError, "#{text.inspect} is not an issue reference (owner/repo#n)" if match.nil?

          IssueRef.new(owner_repo: T.must(match[:owner_repo]), number: Integer(T.must(match[:number])))
        end
      end

      # The node these facts make over its body.
      #
      # @param ref [IssueRef] the issue the file is linked to
      # @param body [Body] the file's body, parsed
      # @return [Node]
      sig { params(ref: IssueRef, body: Body).returns(Node) }
      def node(ref:, body:)
        Node.new(
          ref: ref,
          title: title,
          body: body,
          closure: closure,
          labels: labels,
          assignees: assignees,
          blocked_by: blocked_by,
          pull_request: pull_request,
          parent: parent,
          sub_issue_count: sub_issues.size,
          author: author,
          updated_at: updated_at,
        )
      end

      # The facts as the header's `store:` mapping: strings, booleans,
      # nulls, lists of strings and one nested mapping, so YAML writes and
      # reads them as they are.
      #
      # @return [Hash]
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        pull_request = self.pull_request
        {
          "read_at" => read_at,
          "title" => title,
          "state" => closure.nil? ? OPEN_STATE : CLOSED_STATE,
          "state_reason" => closure&.serialize,
          "labels" => labels,
          "assignees" => assignees,
          "parent" => parent&.to_s,
          "blocked_by" => blocked_by.map(&:to_s),
          "sub_issues" => sub_issues.map(&:to_s),
          "pull_request" => pull_request.nil? ? nil : pull_request_h(pull_request),
          "author" => author,
          "updated_at" => updated_at,
        }
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [read_at, title, closure, labels, assignees, blocked_by, parent, sub_issues, pull_request, author, updated_at]
      end

      private

      # @param pull_request [PullRequest]
      # @return [Hash] the PR as the header carries it
      sig { params(pull_request: PullRequest).returns(T::Hash[String, T.untyped]) }
      def pull_request_h(pull_request)
        {
          "url" => pull_request.url,
          "ref" => pull_request.ref.to_s,
          "head" => pull_request.head,
          "title" => pull_request.title,
          "state" => pull_request.merged? ? MERGED_PR_STATE : OPEN_PR_STATE,
          "merged" => pull_request.merged?,
          "mergeable" => pull_request.mergeable.serialize,
          "checks" => pull_request.checks.serialize,
          "labels" => pull_request.labels,
          "patch_comment" => pull_request.patch_comment,
          "head_commit" => pull_request.head_commit&.to_h,
          "rework" => pull_request.rework&.to_h,
        }
      end
    end
  end
end

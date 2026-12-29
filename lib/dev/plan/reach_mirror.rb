# typed: strict
# frozen_string_literal: true

require "pathname"
require "time"
require_relative "../cache_ttl"
require_relative "content"
require_relative "header"
require_relative "issue_ref"
require_relative "merge_base"
require_relative "node"
require_relative "node_facts"
require_relative "plan"
require_relative "reach"
require_relative "sub_issues"
require_relative "workspace"

module Dev
  module Plan
    # The reach as pulled plan files under `.cursor/plans/` (plans#137,
    # *`open` pulls the reach; the driver keeps it fresh*): one file per
    # node the walk loaded — the plan's own, its sub-plans', the blockers
    # outside it in whatever repo — each the file `dev plan pull` would
    # write for the ref, its header's `store:` block the node's facts as
    # the pass read them, its body the issue's. `refresh` writes them all
    # from a reach, through the renderer `pull` uses and never a second
    # read of GitHub: what `open` and `build --local` do before the first
    # pass and the driver after every pass, so the directory is the
    # `LocalStore` a board derives from. A file nothing has is written
    # whole; a clean one — its body the base its `synced_at` names — takes
    # the body and the sync point the node now has, as a pull would; a
    # dirty one keeps its body and its sync point, which are the guard's,
    # and takes the header alone. `sweep` removes what a driver left and
    # nobody edited: `read_at` past the TTL, body clean.
    class ReachMirror
      extend T::Sig

      # A node whose store carries no `updated_at`: nothing to record as
      # the file's sync point, so no file the guard could judge.
      class NoSyncPointError < RuntimeError; end

      # The instant now, what `read_at` records; the wall clock by default.
      Clock = T.type_alias { T.proc.returns(Time) }
      DEFAULT_CLOCK = T.let(-> { Time.now }, Clock)

      # A linked file as read: where it is and what it holds.
      class LinkedFile < T::Struct
        const :path, Pathname
        const :content, Content
      end

      # @param workspace [Workspace] where the plan files live and are named
      # @param merge_base [MergeBase] the sync guard's record of each file's base
      # @param clock [Proc] the instant now
      sig { params(workspace: Workspace, merge_base: MergeBase, clock: Clock).void }
      def initialize(workspace:, merge_base:, clock: DEFAULT_CLOCK)
        @workspace = workspace
        @merge_base = merge_base
        @clock = clock
      end

      # Every node of the reach written as its pulled plan file, at one
      # `read_at`. A sub-plan whose own plan the walk could not read is
      # skipped: its sub-issues are nobody's to list, and a file naming
      # none would read as a leaf where GitHub said it could not be read.
      #
      # @param reach [Reach] what a pass read
      # @return [Array<Pathname>] the files written, in the reach's order
      # @raise [NoSyncPointError] a node without `updated_at`
      sig { params(reach: Reach).returns(T::Array[Pathname]) }
      def refresh(reach)
        read_at = @clock.call.utc.iso8601
        files = linked_files
        reach.nodes.values.filter_map do |node|
          plan = reach.plans[node.ref]
          next if node.sub_plan? && plan.nil?

          facts = NodeFacts.of(node, sub_issues: plan ? plan.nodes.map(&:ref) : [], read_at: read_at)
          existing = files[node.ref]
          path = existing ? existing.path : @workspace.plan_path(node.repo, node.ref.number, node.title)
          write(path, node, facts, existing&.content, sub_issues_render(plan))
          path
        end
      end

      # The files a driver left and nobody edited, removed: each whose
      # `read_at` is past the TTL and whose body is the base its sync
      # point names. A file without a `store:` block, one whose base the
      # guard no longer holds, and one with a body of its own all stay —
      # none is known to be the driver's alone.
      #
      # @param ttl [Dev::CacheTtl] how long a file stands after its last read
      # @param now [Time] what `read_at` is aged against
      # @return [Array<Pathname>] the files removed
      sig { params(ttl: Dev::CacheTtl, now: Time).returns(T::Array[Pathname]) }
      def sweep(ttl:, now:)
        linked_files.values.select { |file| stale?(file.content, ttl, now) && clean?(file.content) }.map do |file|
          file.path.delete
          file.path
        end
      end

      private

      # One node's file: written whole when there is none, the body and
      # sync point taken when the file is clean, the header alone when it
      # is dirty. Frontmatter and the session comment are the editor's
      # and ride through either way; the sub-issues render is GitHub's
      # and is the fresh one either way. The guard's base is recorded
      # under the new sync point whenever the body is — the same write a
      # pull makes — and never when the body is the operator's.
      #
      # @param path [Pathname]
      # @param node [Node] as the pass read it
      # @param facts [NodeFacts] the node's facts under `store:`
      # @param existing [Content, nil] the file as it is, when there is one
      # @param sub_issues [String, nil] the sub-issues render
      # @return [void]
      # @raise [NoSyncPointError]
      sig { params(path: Pathname, node: Node, facts: NodeFacts, existing: T.nilable(Content), sub_issues: T.nilable(String)).void }
      def write(path, node, facts, existing, sub_issues)
        body = Dev::Plan.from_issue_body(node.body.text)
        synced_at = node.updated_at
        raise NoSyncPointError, "#{node.ref} carries no updated_at — nothing to record as #{path}'s sync point" if synced_at.nil?

        if existing && dirty?(existing, body)
          existing.with_header(T.must(existing.header).with_store(facts)).with_sub_issues(sub_issues).write(path)
        else
          header = Header.new(owner_repo: node.repo, number: node.ref.number, synced_at: synced_at, store: facts)
          (existing || Content.new(header: nil, frontmatter: nil, body: body))
            .with_header(header).with_body(body).with_sub_issues(sub_issues).write(path)
          @merge_base.write(node.repo, node.ref.number, body, synced_at: synced_at)
        end
      end

      # Whether the file's body is the operator's: other than the base
      # its sync point names — or, when the guard holds no base for it,
      # other than the issue's body as now read, the one text it can be
      # judged against.
      #
      # @param content [Content] a linked file
      # @param body [String] the issue's body as the pass read it
      # @return [Boolean]
      sig { params(content: Content, body: String).returns(T::Boolean) }
      def dirty?(content, body)
        content.body != (base_of(content) || body)
      end

      # Whether the file's body is known to be the issue's: the guard
      # holds its base, and the body is that base.
      #
      # @param content [Content] a linked file
      # @return [Boolean]
      sig { params(content: Content).returns(T::Boolean) }
      def clean?(content)
        base = base_of(content)
        !base.nil? && content.body == base
      end

      # @param content [Content] a linked file
      # @return [String, nil] the base its sync point names, when the guard holds it
      sig { params(content: Content).returns(T.nilable(String)) }
      def base_of(content)
        header = T.must(content.header)
        @merge_base.read(header.owner_repo, header.number, synced_at: header.synced_at)
      end

      # Whether the file's `read_at` is past the TTL. A file without the
      # block, or with a `read_at` that is not an instant, is not stale:
      # nothing says when a driver last read it.
      #
      # @param content [Content] a linked file
      # @param ttl [Dev::CacheTtl]
      # @param now [Time]
      # @return [Boolean]
      sig { params(content: Content, ttl: Dev::CacheTtl, now: Time).returns(T::Boolean) }
      def stale?(content, ttl, now)
        facts = T.must(content.header).store
        return false if facts.nil?

        ttl.expired?(Time.iso8601(facts.read_at), now: now)
      rescue ArgumentError
        false
      end

      # @param plan [Plan, nil] the plan the node heads, when the walk loaded one
      # @return [String, nil] its sub-issues rendered as `pull` renders
      #   them — a blocker listed while the sub-issue is open; nil for a leaf
      sig { params(plan: T.nilable(Plan)).returns(T.nilable(String)) }
      def sub_issues_render(plan)
        return nil if plan.nil? || plan.leaf?

        SubIssues.render(
          plan.nodes.map do |node|
            SubIssues::Entry.new(
              ref: node.ref.to_s, title: node.title, state: node.open? ? NodeFacts::OPEN_STATE : NodeFacts::CLOSED_STATE,
              assignees: node.assignees, blocked_by: node.open? ? node.blocked_by.map(&:to_s) : [],
            )
          end,
        )
      end

      # Every plan file of the directory carrying a header, by the issue
      # it is linked to; the first in name order stands for an issue two
      # files name, as `pull` finds the linked file.
      #
      # @return [Hash{IssueRef => LinkedFile}]
      sig { returns(T::Hash[IssueRef, LinkedFile]) }
      def linked_files
        plans_dir = @workspace.plans_dir
        return {} unless plans_dir.directory?

        plans_dir.glob(Workspace::PLAN_GLOB).sort.each_with_object({}) do |path, files|
          content = Content.parse(path.read)
          header = content.header
          next if header.nil?

          files[IssueRef.new(owner_repo: header.owner_repo, number: header.number)] ||= LinkedFile.new(path: path, content: content)
        end
      end
    end
  end
end

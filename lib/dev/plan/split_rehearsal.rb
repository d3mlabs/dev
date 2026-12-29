# typed: strict
# frozen_string_literal: true

require "pathname"
require "time"
require "tmpdir"
require_relative "body"
require_relative "check"
require_relative "checks"
require_relative "content"
require_relative "graph_reader"
require_relative "header"
require_relative "issue_ref"
require_relative "local_store"
require_relative "node"
require_relative "node_draft"
require_relative "node_facts"
require_relative "plan"
require_relative "reach"
require_relative "split_stage"
require_relative "store"

module Dev
  module Plan
    # `graph --check` over the plan as the staged split would leave it,
    # before anything is created (plans#137, *the pre-apply check runs
    # through `LocalStore`*): the plan's reach as the store reads it,
    # written as pulled plan files into a directory of their own — each
    # file a header carrying the node's facts over its body — with the
    # stage laid over it: the root's `## Subtasks` as applied, a node the
    # stage rewrites carrying its draft's body, a node it creates a
    # provisional ref with the draft's body, `manual` label, champion and
    # edges. `LocalStore` reads the directory back, the reader and the
    # checks run over it as they run over GitHub, and every finding that
    # names a provisional ref names the slug instead.
    class SplitRehearsal
      extend T::Sig

      # Where provisional numbers start: past any issue a repo has, so a
      # message naming one reads as nothing real until it is described.
      PROVISIONAL_BASE = 9_000_000
      # The sync point the rehearsal's headers carry: no issue was synced.
      SYNCED_AT = "rehearsal"

      # One finding, the slugs in place of provisional refs.
      class Finding < T::Struct
        const :failure, T::Boolean
        const :text, String
      end

      # @param graph_reader [GraphReader] over the real store
      # @param store [Store] the real one, for an issue the stage newly consumes
      # @param clock [Proc] the instant the files are written as read at
      sig { params(graph_reader: GraphReader, store: Store, clock: T.proc.returns(Time)).void }
      def initialize(graph_reader:, store:, clock: -> { Time.now })
        @graph_reader = graph_reader
        @store = store
        @clock = clock
      end

      # Check the staged plan.
      #
      # @param plan [Plan] the plan being split, as the store reads it
      # @param stage [SplitStage] the staged section
      # @param drafts [Hash{String => NodeDraft}] each entry's draft, by slug
      # @param champion [String, nil] the login a manual node is assigned at apply
      # @return [Array<Finding>]
      sig do
        params(plan: Plan, stage: SplitStage, drafts: T::Hash[String, NodeDraft], champion: T.nilable(String))
          .returns(T::Array[Finding])
      end
      def call(plan:, stage:, drafts:, champion:)
        refs = provisional_refs(stage)
        reach = @graph_reader.reach(plan.ref)
        Dir.mktmpdir("dev-plan-rehearsal-") do |dir|
          directory = Pathname.new(dir)
          write_reach(directory, reach, plan, stage, refs)
          write_externals(directory, reach, stage, drafts, refs)
          stage.entries.each_with_index do |entry, index|
            node = staged_node(plan, entry, drafts.fetch(entry.slug), refs, champion)
            write_file(directory / "staged-#{index}.plan.md", node, sub_issues: [], read_at: read_at)
          end
          checks = Checks.new(reach: GraphReader.new(store: LocalStore.new(directory: directory)).reach(plan.ref)).call
          checks.map { |check| Finding.new(failure: check.failure?, text: describe(check, refs)) }
        end
      end

      private

      # Each entry's ref: the node it rewrites, else a provisional one in
      # its repo; the mappings' refs beside them, so a token resolves.
      #
      # @return [Hash{String => IssueRef}] by slug
      sig { params(stage: SplitStage).returns(T::Hash[String, IssueRef]) }
      def provisional_refs(stage)
        refs = stage.map
        stage.entries.each_with_index do |entry, index|
          refs[entry.slug] ||= IssueRef.new(owner_repo: entry.repo, number: PROVISIONAL_BASE + index)
        end
        refs
      end

      # Every node the reach read, as a pulled plan file: the root over its
      # nodes as they will be, every other node as it is, a node the stage
      # rewrites left to its entry.
      sig { params(directory: Pathname, reach: Reach, plan: Plan, stage: SplitStage, refs: T::Hash[String, IssueRef]).void }
      def write_reach(directory, reach, plan, stage, refs)
        rewritten = stage.entries.filter_map(&:rewrites)
        reach.nodes.each_value.with_index do |node, index|
          next if rewritten.include?(node.ref)

          if node.ref == plan.ref
            created = stage.entries.reject(&:rewrites).map { |entry| refs.fetch(entry.slug) }
            root = with_body(node, stage.applied(refs).write_into(node.body.text))
            write_file(directory / "reach-#{index}.plan.md", root, sub_issues: plan.nodes.map(&:ref) + created, read_at: read_at)
          else
            write_file(directory / "reach-#{index}.plan.md", node, sub_issues: reach.plans[node.ref]&.nodes&.map(&:ref) || [], read_at: read_at)
          end
        end
      end

      # An issue the stage newly consumes that the reach did not load,
      # read as a leaf so the check can match its Provides; one the store
      # refuses is left out, and the check names it as unreadable.
      sig do
        params(
          directory: Pathname, reach: Reach, stage: SplitStage, drafts: T::Hash[String, NodeDraft], refs: T::Hash[String, IssueRef],
        ).void
      end
      def write_externals(directory, reach, stage, drafts, refs)
        named = stage.entries.flat_map { |entry| drafts.fetch(entry.slug).blocked_by(refs) }.uniq
        (named - reach.nodes.keys - refs.values).each_with_index do |ref, index|
          node = @store.fetch_leaf(ref)
          write_file(directory / "external-#{index}.plan.md", node, sub_issues: [], read_at: read_at)
        rescue Store::UnreadableError
          next
        end
      end

      # @param plan [Plan]
      # @param entry [SplitStage::Entry]
      # @param draft [NodeDraft]
      # @param refs [Hash{String => IssueRef}]
      # @param champion [String, nil]
      # @return [Node] the entry as the node it becomes, over the existing node's marks when it rewrites one
      sig do
        params(
          plan: Plan, entry: SplitStage::Entry, draft: NodeDraft, refs: T::Hash[String, IssueRef], champion: T.nilable(String),
        ).returns(Node)
      end
      def staged_node(plan, entry, draft, refs, champion)
        existing = entry.rewrites && plan.nodes.find { |node| node.ref == entry.rewrites }
        labels = (existing&.labels || []) | (entry.manual ? [Node::MANUAL_LABEL] : [])
        assignees = existing&.assignees || []
        assignees = [champion] if assignees.empty? && entry.manual && champion
        Node.new(
          ref: refs.fetch(entry.slug),
          title: entry.title,
          body: Body.parse(draft.issue_body(refs), owner_repo: entry.repo),
          closure: existing&.closure,
          labels: labels,
          assignees: assignees,
          blocked_by: ((existing&.blocked_by || []) + draft.blocked_by(refs)).uniq,
          pull_request: existing&.pull_request,
          parent: plan.ref,
          sub_issue_count: existing&.sub_issue_count || 0,
          author: existing&.author || "",
          updated_at: existing&.updated_at,
        )
      end

      # @param node [Node]
      # @param text [String] the body to carry instead
      # @return [Node]
      sig { params(node: Node, text: String).returns(Node) }
      def with_body(node, text)
        Node.new(
          ref: node.ref, title: node.title, body: Body.parse(text, owner_repo: node.ref.owner_repo), closure: node.closure,
          labels: node.labels, assignees: node.assignees, blocked_by: node.blocked_by, pull_request: node.pull_request,
          parent: node.parent, sub_issue_count: node.sub_issue_count, author: node.author, updated_at: node.updated_at,
        )
      end

      # A node as a pulled plan file: the header's `store:` its facts, the body its own.
      sig { params(path: Pathname, node: Node, sub_issues: T::Array[IssueRef], read_at: String).void }
      def write_file(path, node, sub_issues:, read_at:)
        facts = NodeFacts.of(node, sub_issues: sub_issues, read_at: read_at)
        header = Header.new(owner_repo: node.ref.owner_repo, number: node.ref.number, synced_at: SYNCED_AT, store: facts)
        path.write(Content.new(header: header, frontmatter: nil, body: node.body.text).render)
      end

      sig { returns(String) }
      def read_at
        @clock.call.utc.iso8601
      end

      # @param check [Check] a finding over the rehearsal
      # @param refs [Hash{String => IssueRef}] each slug's ref
      # @return [String] the finding with every provisional ref named as its slug
      sig { params(check: Check, refs: T::Hash[String, IssueRef]).returns(String) }
      def describe(check, refs)
        refs.reduce(check.to_s) do |text, (slug, ref)|
          ref.number >= PROVISIONAL_BASE ? text.gsub(ref.to_s, slug) : text
        end
      end
    end
  end
end

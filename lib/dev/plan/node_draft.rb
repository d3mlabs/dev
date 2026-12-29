# typed: strict
# frozen_string_literal: true

require_relative "body"
require_relative "header"
require_relative "issue_ref"
require_relative "node"
require_relative "prefill"
require_relative "split_proposal"
require_relative "templates"
require_relative "workspace"

module Dev
  module Plan
    # One node of a split as a plan file under the stage, before it is an
    # issue: a templated body (goal, Success criteria, Background into the
    # parent, the four `### Scope` subsections) under a few fact lines the
    # issue never carries — `Repo:` (where the node routes), `Node:` (the
    # existing node this draft rewrites, at the `updated_at` it was read:
    # the apply's conflict guard), `Manual:`, `Kept:` (the body is the
    # node's own, its Consumes grown by the entries the proposal added) —
    # with `Model:` kept, since `build-node` reads it from the issue. A
    # sibling of the stage has no number yet, so the draft names it by
    # its file: `[repo#?](01-base.plan.md)`; the apply resolves every
    # token to the ref it created, and a Consumes entry's tokens are the
    # order it creates in. A bare `#anchor` the proposal wrote is made
    # the plan's URL and anchor, the one place it can have meant.
    class NodeDraft
      extend T::Sig

      # The file is not a draft the stage wrote: no title, no `Repo:`.
      class MalformedError < RuntimeError; end
      # A token names a sibling the stage has no file or ref for.
      class UnresolvedSiblingError < RuntimeError; end

      REPO_LINE = /^Repo: (?<value>\S+)$/
      NODE_LINE = /^Node: (?<ref>\S+) @ (?<synced_at>\S+)$/
      MANUAL_LINE = /^Manual: yes$/
      KEPT_LINE = /^Kept: yes$/
      FACT_LINE = /^(?:Repo|Node|Manual|Kept): .*\n/
      # A Consumes section with no entry says so in one word.
      NOTHING_LINE = /\ANothing\.?\s*\z/i
      SIBLING_TOKEN = %r{\[(?<repo>[\w.-]+/[\w.-]+)#\?\]\((?<basename>[^)\s]+\.plan\.md)\)}
      FILE_SUFFIX = ".plan.md"
      # A link to a bare `#anchor`: on the node's own page it points at
      # nothing — the proposal meant a section of the plan.
      BARE_ANCHOR = /\]\(#(?=[^)]+\))/

      sig { returns(String) }
      attr_reader :basename

      sig { returns(String) }
      attr_reader :title

      # @return [String] "owner/repo" the node routes to
      sig { returns(String) }
      attr_reader :repo

      # @return [IssueRef, nil] the existing node this draft rewrites; nil for a node to create
      sig { returns(T.nilable(IssueRef)) }
      attr_reader :node

      # @return [String, nil] the node's `updated_at` when the draft was written
      sig { returns(T.nilable(String)) }
      attr_reader :node_synced_at

      # @return [String] the file's text
      sig { returns(String) }
      attr_reader :text

      # @param basename [String] the file's name under the stage
      # @param text [String] the file's text
      # @raise [MalformedError]
      sig { params(basename: String, text: String).void }
      def initialize(basename:, text:)
        @basename = basename
        @text = text
        @title = T.let(self.class.fact(basename, text, /\A# (?<value>.+)$/, "opens with no `# <title>` line").strip, String)
        @repo = T.let(self.class.fact(basename, text, REPO_LINE, "carries no `Repo: owner/repo` line"), String)
        node = NODE_LINE.match(text)
        @node = T.let(node && self.class.node_ref(basename, T.must(node[:ref]), @repo), T.nilable(IssueRef))
        @node_synced_at = T.let(node && T.must(node[:synced_at]), T.nilable(String))
        @manual = T.let(text.match?(MANUAL_LINE), T::Boolean)
        @kept = T.let(text.match?(KEPT_LINE), T::Boolean)
        @body = T.let(Body.parse(text, owner_repo: @repo), Body)
      end

      class << self
        extend T::Sig

        # @param basename [String] for the message
        # @param text [String] the file's text
        # @param line [Regexp] with a `value` group
        # @param missing [String] what a file without it lacks
        # @return [String] the value
        # @raise [MalformedError]
        sig { params(basename: String, text: String, line: Regexp, missing: String).returns(String) }
        def fact(basename, text, line, missing)
          value = line.match(text)&.[](:value)
          raise MalformedError, "#{basename} #{missing}" if value.nil?

          value
        end

        # @return [IssueRef] the `Node:` line's ref
        # @raise [MalformedError]
        sig { params(basename: String, text: String, repo: String).returns(IssueRef) }
        def node_ref(basename, text, repo)
          IssueRef.parse(text, default_repo: repo)
        rescue IssueRef::MalformedError => e
          raise MalformedError, "#{basename}: #{e.message}"
        end

        # @param index [Integer] the node's position in the proposal
        # @param title [String]
        # @return [String] `NN-<slug>.plan.md`
        sig { params(index: Integer, title: String).returns(String) }
        def basename(index, title)
          format("%02d-%s%s", index, Workspace.slugify(title), FILE_SUFFIX)
        end

        # Render a proposal entry as a draft. A sibling the re-run keeps as
        # it is has a ref already, written in place of a token.
        #
        # @param proposal [SplitProposal] the whole proposal, for the siblings' names
        # @param index [Integer] which entry
        # @param parent [IssueRef] the plan being split
        # @param parent_title [String]
        # @param node [Node, nil] the existing node the entry rewrites
        # @param kept [Hash{Integer => IssueRef}] the entries kept as existing nodes, by index
        # @return [NodeDraft]
        sig do
          params(
            proposal: SplitProposal, index: Integer, parent: IssueRef, parent_title: String, node: T.nilable(Node),
            kept: T::Hash[Integer, IssueRef],
          ).returns(NodeDraft)
        end
        def compose(proposal:, index:, parent:, parent_title:, node: nil, kept: {})
          entry = proposal.entries.fetch(index)
          new(basename: basename(index, entry.title), text: render(entry, proposal, parent, parent_title, node, kept))
        end

        # Render a node the re-run keeps whose proposal entry names
        # Consumes entries its body lacks: the node's own body, prose
        # untouched, the entries added under `#### Consumes`, under the
        # node's facts and `Kept: yes`.
        #
        # @param proposal [SplitProposal] the whole proposal, for the siblings' names
        # @param index [Integer] which entry
        # @param node [Node] the kept node
        # @param consumes [Array<SplitProposal::Consumption>] the entries the node's Consumes lack
        # @param kept [Hash{Integer => IssueRef}] the entries kept as existing nodes, by index
        # @return [NodeDraft]
        sig do
          params(
            proposal: SplitProposal, index: Integer, node: Node, consumes: T::Array[SplitProposal::Consumption],
            kept: T::Hash[Integer, IssueRef],
          ).returns(NodeDraft)
        end
        def keep(proposal:, index:, node:, consumes:, kept:)
          entry = proposal.entries.fetch(index)
          facts = ["Repo: #{entry.repo}", "Node: #{node.ref} @ #{T.must(node.updated_at)}", "Kept: yes"]
          body = node.body.text.sub(/\A(# .+\n)\n*/, "\\1\n#{facts.join("\n")}\n\n")
          lines = consumes_lines(consumes, proposal, entry.repo, kept)
          new(basename: basename(index, entry.title), text: Dev::Plan.to_issue_body(with_consumes(body, lines)))
        end

        private

        # The body with `lines` added under `#### Consumes`: after the
        # entries it has, or in place of `Nothing` or an empty section.
        # What follows the list — a design paragraph — stays.
        #
        # @param body [String]
        # @param lines [Array<String>] the `` - `name` — <ref> `` lines
        # @return [String]
        sig { params(body: String, lines: T::Array[String]).returns(String) }
        def with_consumes(body, lines)
          section = /^#{Regexp.escape(Body::CONSUMES_HEADING)}\n(?<content>.*?)(?=^#|\z)/m
          added = lines.map { |line| "#{line}\n" }
          body.sub(section) do
            content = T.must(T.must(Regexp.last_match)[:content]).lines
            last_entry = content.rindex { |line| line.chomp.match?(Body::LIST_ITEM) }
            grown =
              if last_entry
                content.take(last_entry + 1) + added + content.drop(last_entry + 1)
              else
                rest = content.drop_while { |line| line.strip.empty? || line.match?(NOTHING_LINE) }
                ["\n"] + added + ["\n"] + rest.drop_while { |line| line.strip.empty? }
              end
            "#{Body::CONSUMES_HEADING}\n#{grown.join}"
          end
        end

        sig do
          params(
            entry: SplitProposal::Entry, proposal: SplitProposal, parent: IssueRef, parent_title: String, node: T.nilable(Node),
            kept: T::Hash[Integer, IssueRef],
          ).returns(String)
        end
        def render(entry, proposal, parent, parent_title, node, kept)
          facts = ["Repo: #{entry.repo}"]
          facts << "Node: #{node.ref} @ #{T.must(node.updated_at)}" if node
          facts << "Manual: yes" if entry.manual
          facts << "Model: #{entry.model}" if entry.model
          background = Prefill.background(Prefill::Parent.new(ref: parent, title: parent_title, html_url: parent.url))
          Dev::Plan.to_issue_body(anchored_to(parent, <<~MARKDOWN))
            # #{entry.title}

            #{facts.join("\n")}

            #{Body::GOAL_HEADING}

            #{entry.goal}

            #{Body::SUCCESS_CRITERIA_HEADING}

            #{entry.success_criteria.map { |criterion| "- #{criterion}" }.join("\n")}

            ## Tech design

            #{Templates::BACKGROUND_HEADING}

            #{background}

            #{Body::SCOPE_HEADING}

            #{Body::IN_HEADING}

            #{entry.in_text}

            #{Body::OUT_HEADING}

            #{out(entry, proposal, kept)}

            #{Body::PROVIDES_HEADING}

            #{entry.provides.map { |contract| "- `#{contract.name}` — #{contract.text}" }.join("\n")}

            #{Body::CONSUMES_HEADING}

            #{consumes(entry, proposal, kept)}

            #{entry.design}
          MARKDOWN
        end

        # Every bare `#anchor` link in the rendered body made the plan's:
        # the template has no anchors of its own, so a bare one is the
        # agent linking the plan's section as the rule asks, short of the
        # URL. A kept node's own body is the author's and is not rewritten.
        #
        # @param parent [IssueRef] the plan being split
        # @param markdown [String] the rendered body
        # @return [String]
        sig { params(parent: IssueRef, markdown: String).returns(String) }
        def anchored_to(parent, markdown)
          markdown.gsub(BARE_ANCHOR, "](#{parent.url}#")
        end

        # @return [String] the Out prose, then one line per nearby sibling
        sig { params(entry: SplitProposal::Entry, proposal: SplitProposal, kept: T::Hash[Integer, IssueRef]).returns(String) }
        def out(entry, proposal, kept)
          near = entry.near.map { |index| "- #{sibling(proposal, index, entry.repo, kept)} — #{proposal.entries.fetch(index).title}" }
          [entry.out_text, *near].join("\n")
        end

        # @return [String] one `` `name` — <ref> `` line per entry, "Nothing" for none
        sig { params(entry: SplitProposal::Entry, proposal: SplitProposal, kept: T::Hash[Integer, IssueRef]).returns(String) }
        def consumes(entry, proposal, kept)
          return "Nothing" if entry.consumes.empty?

          consumes_lines(entry.consumes, proposal, entry.repo, kept).join("\n")
        end

        # @param consumes [Array<SplitProposal::Consumption>]
        # @param proposal [SplitProposal]
        # @param from [String] the repo the lines are read in
        # @param kept [Hash{Integer => IssueRef}]
        # @return [Array<String>] one `` - `name` — <ref> `` line per entry
        sig do
          params(
            consumes: T::Array[SplitProposal::Consumption], proposal: SplitProposal, from: String, kept: T::Hash[Integer, IssueRef],
          ).returns(T::Array[String])
        end
        def consumes_lines(consumes, proposal, from, kept)
          consumes.map do |consumption|
            source = consumption.from
            target = source.is_a?(Integer) ? sibling(proposal, source, from, kept) : source.relative_to(from)
            "- `#{consumption.name}` — #{target}"
          end
        end

        # @return [String] a kept sibling's ref, else `[repo#?](NN-slug.plan.md)` — the sibling by its draft
        sig { params(proposal: SplitProposal, index: Integer, from: String, kept: T::Hash[Integer, IssueRef]).returns(String) }
        def sibling(proposal, index, from, kept)
          ref = kept[index]
          return ref.relative_to(from) if ref

          entry = proposal.entries.fetch(index)
          "[#{entry.repo}#?](#{basename(index, entry.title)})"
        end
      end

      sig { returns(T::Boolean) }
      def manual?
        @manual
      end

      # @return [Boolean] whether the body is a kept node's own, its Consumes grown
      sig { returns(T::Boolean) }
      def kept?
        @kept
      end

      # @return [String, nil] the `Model:` line's id
      sig { returns(T.nilable(String)) }
      def model
        @body.model
      end

      # @return [Array<String>] the sibling drafts this one's Consumes name — what it waits on
      sig { returns(T::Array[String]) }
      def consumed_siblings
        @body.consumes.flat_map { |consumption| consumption.text.scan(SIBLING_TOKEN).map { |_repo, basename| basename.to_s } }.uniq
      end

      # @return [Array<IssueRef>] the issues outside the stage this one's Consumes name
      sig { returns(T::Array[IssueRef]) }
      def consumed_refs
        @body.consumes.flat_map(&:refs).uniq
      end

      # @return [Array<String>] every sibling draft named anywhere in the text
      sig { returns(T::Array[String]) }
      def siblings
        @text.scan(SIBLING_TOKEN).map { |_repo, basename| basename.to_s }.uniq
      end

      # The body the issue carries: the fact lines gone, every sibling
      # token the ref it stands for. Under `pending`, a token for a sibling
      # not yet created is left as written — the apply resolves it once
      # every sibling has a number.
      #
      # @param refs [Hash{String => IssueRef}] each sibling draft's ref, by basename
      # @param pending [Boolean] leave a token `refs` cannot resolve
      # @return [String]
      # @raise [UnresolvedSiblingError] when a token names a draft `refs` lacks, unless `pending`
      sig { params(refs: T::Hash[String, IssueRef], pending: T::Boolean).returns(String) }
      def issue_body(refs, pending: false)
        body = @text.gsub(FACT_LINE, "").sub(/\A(# .+\n)\n+/, "\\1\n")
        body.gsub(SIBLING_TOKEN) do
          token = T.must(Regexp.last_match)
          ref = refs[token[:basename].to_s]
          next token.to_s if ref.nil? && pending
          raise UnresolvedSiblingError, "#{@basename} names #{token[:basename]}, which the stage has no issue for" if ref.nil?

          ref.relative_to(@repo)
        end
      end

      # @param refs [Hash{String => IssueRef}] as for `issue_body`
      # @return [Boolean] whether every sibling the text names has a ref
      sig { params(refs: T::Hash[String, IssueRef]).returns(T::Boolean) }
      def resolvable?(refs)
        siblings.all? { |basename| refs.key?(basename) }
      end

      # @param refs [Hash{String => IssueRef}] as for `issue_body`
      # @return [Array<IssueRef>] the `blocked_by` edges the Consumes entries call for
      # @raise [UnresolvedSiblingError]
      sig { params(refs: T::Hash[String, IssueRef]).returns(T::Array[IssueRef]) }
      def blocked_by(refs)
        siblings = consumed_siblings.map do |basename|
          refs[basename] || raise(UnresolvedSiblingError, "#{@basename} waits on #{basename}, which the stage has no issue for")
        end
        (siblings + consumed_refs).uniq
      end
    end
  end
end

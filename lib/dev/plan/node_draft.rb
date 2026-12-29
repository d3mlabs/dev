# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "body"
require_relative "content"
require_relative "draft_header"
require_relative "issue_ref"
require_relative "node"
require_relative "prefill"
require_relative "split_proposal"
require_relative "split_stage"
require_relative "templates"

module Dev
  module Plan
    # One staged node as a plan file beside the plan (plans#137): a draft
    # header naming its slug and plan, then the body the issue will
    # carry — a templated one rendered from the proposal (goal, Success
    # criteria, Background into the parent, the four `### Scope`
    # subsections), or a kept node's own with the Consumes entries the
    # proposal added. Every other fact of the node — its repo, `manual`,
    # the node it rewrites — is the plan's `## Subtasks` line's; the file
    # carries none, so the body is the issue's as it is.
    #
    # A sibling of the stage has no number yet, so the draft names it by
    # its slug in the plan's repo: `owner/repo#slug`. The apply resolves
    # every token to the ref it created; a Consumes entry's tokens are the
    # order it creates in. A bare `#anchor` the proposal wrote is made the
    # plan's URL and anchor, the one place it can have meant.
    class NodeDraft
      extend T::Sig

      # The file is not a draft the split rendered: no draft header, or no title.
      class MalformedError < RuntimeError; end
      # A token names a sibling the stage has no ref for.
      class UnresolvedSiblingError < RuntimeError; end

      # A Consumes section with no entry says so in one word.
      NOTHING_LINE = /\ANothing\.?\s*\z/i
      # `owner/repo#slug`: a sibling not yet an issue. A slug starts with a
      # letter, so no ref reads as one; the look-around keeps a URL's
      # `issues/1#anchor` and a word's tail out.
      SIBLING_TOKEN = %r{(?<![\w./-])(?<repo>[\w.-]+/[\w.-]+)#(?<slug>#{DraftHeader::SLUG.source})(?![\w-])}
      # A link to a bare `#anchor`: on the node's own page it points at
      # nothing — the proposal meant a section of the plan.
      BARE_ANCHOR = /\]\(#(?=[^)]+\))/

      # @return [Pathname] where the draft is, or goes
      sig { returns(Pathname) }
      attr_reader :path

      sig { returns(DraftHeader) }
      attr_reader :header

      # @return [String] the body the issue will carry
      sig { returns(String) }
      attr_reader :body

      # @return [String] "owner/repo" the node routes to — the section's fact, for the refs the body names
      sig { returns(String) }
      attr_reader :repo

      # @param path [Pathname]
      # @param header [DraftHeader]
      # @param body [String]
      # @param repo [String] "owner/repo" the node routes to
      sig { params(path: Pathname, header: DraftHeader, body: String, repo: String).void }
      def initialize(path:, header:, body:, repo:)
        @path = path
        @header = header
        @body = body
        @repo = repo
        @parsed = T.let(Body.parse(body, owner_repo: repo), Body)
      end

      class << self
        extend T::Sig

        # A draft as the file holds it.
        #
        # @param path [Pathname] the file
        # @param repo [String] "owner/repo" the node routes to, as the section says
        # @return [NodeDraft]
        # @raise [MalformedError] a file without a draft header or a title
        sig { params(path: Pathname, repo: String).returns(NodeDraft) }
        def read(path, repo:)
          content = Content.parse(path.read)
          header = content.draft
          raise MalformedError, "#{path} carries no draft header (`slug:` and `plan:`)" if header.nil?

          draft = new(path: path, header: header, body: content.body, repo: repo)
          draft.title
          draft
        end

        # Render a proposal entry as a draft. A sibling the stage knows
        # the issue of is named by its ref, written in place of a token.
        #
        # @param entry [SplitProposal::Entry] the node
        # @param proposal [SplitProposal] the whole proposal, for the siblings' names
        # @param parent [IssueRef] the plan being split
        # @param parent_title [String]
        # @param map [Hash{String => IssueRef}] the siblings that are nodes already, by slug
        # @param path [Pathname] where the draft goes
        # @return [NodeDraft]
        sig do
          params(
            entry: SplitProposal::Entry, proposal: SplitProposal, parent: IssueRef, parent_title: String,
            map: T::Hash[String, IssueRef], path: Pathname,
          ).returns(NodeDraft)
        end
        def compose(entry:, proposal:, parent:, parent_title:, map:, path:)
          header = DraftHeader.new(slug: entry.slug, plan: parent)
          new(path: path, header: header, body: render(entry, proposal, parent, parent_title, map), repo: entry.repo)
        end

        # A node the re-run keeps whose proposal entry names Consumes
        # entries its body lacks: the node's own body, prose untouched,
        # the entries added under `#### Consumes`.
        #
        # @param entry [SplitProposal::Entry] the node as proposed
        # @param proposal [SplitProposal] the whole proposal, for the siblings' names
        # @param node [Node] the kept node
        # @param consumes [Array<SplitProposal::Consumption>] the entries the node's Consumes lack
        # @param parent [IssueRef] the plan being split
        # @param map [Hash{String => IssueRef}] the siblings that are nodes already, by slug
        # @param path [Pathname] where the draft goes
        # @return [NodeDraft]
        sig do
          params(
            entry: SplitProposal::Entry, proposal: SplitProposal, node: Node, consumes: T::Array[SplitProposal::Consumption],
            parent: IssueRef, map: T::Hash[String, IssueRef], path: Pathname,
          ).returns(NodeDraft)
        end
        def keep(entry:, proposal:, node:, consumes:, parent:, map:, path:)
          header = DraftHeader.new(slug: entry.slug, plan: parent)
          lines = consumes_lines(consumes, proposal, entry.repo, map)
          body = Dev::Plan.to_issue_body(with_consumes(node.body.text, lines))
          new(path: path, header: header, body: body, repo: entry.repo)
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
            entry: SplitProposal::Entry, proposal: SplitProposal, parent: IssueRef, parent_title: String,
            map: T::Hash[String, IssueRef],
          ).returns(String)
        end
        def render(entry, proposal, parent, parent_title, map)
          facts = entry.model ? "Model: #{entry.model}\n\n" : ""
          background = Prefill.background(Prefill::Parent.new(ref: parent, title: parent_title, html_url: parent.url))
          Dev::Plan.to_issue_body(anchored_to(parent, <<~MARKDOWN))
            # #{entry.title}

            #{facts}#{Body::GOAL_HEADING}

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

            #{out(entry, proposal, map)}

            #{Body::PROVIDES_HEADING}

            #{entry.provides.map { |contract| "- `#{contract.name}` — #{contract.text}" }.join("\n")}

            #{Body::CONSUMES_HEADING}

            #{consumes(entry, proposal, map)}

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
        sig { params(entry: SplitProposal::Entry, proposal: SplitProposal, map: T::Hash[String, IssueRef]).returns(String) }
        def out(entry, proposal, map)
          near = entry.near.map { |index| "- #{sibling(proposal, index, entry.repo, map)} — #{proposal.entries.fetch(index).title}" }
          [entry.out_text, *near].join("\n")
        end

        # @return [String] one `` `name` — <ref> `` line per entry, "Nothing" for none
        sig { params(entry: SplitProposal::Entry, proposal: SplitProposal, map: T::Hash[String, IssueRef]).returns(String) }
        def consumes(entry, proposal, map)
          return "Nothing" if entry.consumes.empty?

          consumes_lines(entry.consumes, proposal, entry.repo, map).join("\n")
        end

        # @param consumes [Array<SplitProposal::Consumption>]
        # @param proposal [SplitProposal]
        # @param from [String] the repo the lines are read in
        # @param map [Hash{String => IssueRef}]
        # @return [Array<String>] one `` - `name` — <ref> `` line per entry
        sig do
          params(
            consumes: T::Array[SplitProposal::Consumption], proposal: SplitProposal, from: String, map: T::Hash[String, IssueRef],
          ).returns(T::Array[String])
        end
        def consumes_lines(consumes, proposal, from, map)
          consumes.map do |consumption|
            source = consumption.from
            target = source.is_a?(Integer) ? sibling(proposal, source, from, map) : source.relative_to(from)
            "- `#{consumption.name}` — #{target}"
          end
        end

        # @return [String] a sibling that is a node's ref, else `owner/repo#slug` — the sibling by its slug
        sig { params(proposal: SplitProposal, index: Integer, from: String, map: T::Hash[String, IssueRef]).returns(String) }
        def sibling(proposal, index, from, map)
          entry = proposal.entries.fetch(index)
          ref = map[entry.slug]
          ref ? ref.relative_to(from) : "#{entry.repo}##{entry.slug}"
        end
      end

      sig { returns(String) }
      def slug
        @header.slug
      end

      # @return [String] the H1, which doubles as the issue title
      # @raise [MalformedError] a body without one
      sig { returns(String) }
      def title
        @parsed.title || raise(MalformedError, "#{@path} opens with no `# <title>` line")
      end

      # @return [String, nil] the `Model:` line's id
      sig { returns(T.nilable(String)) }
      def model
        @parsed.model
      end

      # @return [Content] the file's layers: the draft header over the body
      sig { returns(Content) }
      def content
        Content.new(header: nil, draft: @header, frontmatter: nil, body: @body)
      end

      # @return [Array<String>] the slugs this one's Consumes name — what it waits on
      sig { returns(T::Array[String]) }
      def consumed_slugs
        @parsed.consumes.flat_map { |consumption| consumption.text.scan(SIBLING_TOKEN).map { |_repo, slug| slug.to_s } }.uniq
      end

      # @return [Array<IssueRef>] the issues outside the stage this one's Consumes name
      sig { returns(T::Array[IssueRef]) }
      def consumed_refs
        @parsed.consumes.flat_map(&:refs).uniq
      end

      # @return [Array<String>] every sibling slug named anywhere in the body
      sig { returns(T::Array[String]) }
      def sibling_slugs
        @body.scan(SIBLING_TOKEN).map { |_repo, slug| slug.to_s }.uniq
      end

      # The draft as a line of the plan's `## Subtasks`: the title and the
      # Consumes from the body, the other facts the section's.
      #
      # @param manual [Boolean]
      # @param rewrites [IssueRef, nil] the node it rewrites
      # @param rewrites_at [String, nil] that node's `updated_at`
      # @return [SplitStage::Entry]
      sig { params(manual: T::Boolean, rewrites: T.nilable(IssueRef), rewrites_at: T.nilable(String)).returns(SplitStage::Entry) }
      def entry(manual:, rewrites: nil, rewrites_at: nil)
        SplitStage::Entry.new(
          slug: slug, title: title, repo: @repo, manual: manual, consumes: consumed_slugs, consumed_refs: consumed_refs,
          rewrites: rewrites, rewrites_at: rewrites_at,
        )
      end

      # The body the issue carries: every sibling token the ref it stands
      # for. Under `pending`, a token for a sibling not yet created is left
      # as written — the apply resolves it once every sibling has a number.
      #
      # @param refs [Hash{String => IssueRef}] each sibling's ref, by slug
      # @param pending [Boolean] leave a token `refs` cannot resolve
      # @return [String]
      # @raise [UnresolvedSiblingError] when a token names a slug `refs` lacks, unless `pending`
      sig { params(refs: T::Hash[String, IssueRef], pending: T::Boolean).returns(String) }
      def issue_body(refs, pending: false)
        @body.gsub(SIBLING_TOKEN) do
          token = T.must(Regexp.last_match)
          ref = refs[token[:slug].to_s]
          next token.to_s if ref.nil? && pending
          raise UnresolvedSiblingError, "#{slug} names #{token[:slug]}, which the stage has no issue for" if ref.nil?

          ref.relative_to(@repo)
        end
      end

      # @param refs [Hash{String => IssueRef}] as for `issue_body`
      # @return [Boolean] whether every sibling the body names has a ref
      sig { params(refs: T::Hash[String, IssueRef]).returns(T::Boolean) }
      def resolvable?(refs)
        sibling_slugs.all? { |sibling| refs.key?(sibling) }
      end

      # @param refs [Hash{String => IssueRef}] as for `issue_body`
      # @return [Array<IssueRef>] the `blocked_by` edges the Consumes entries call for
      # @raise [UnresolvedSiblingError]
      sig { params(refs: T::Hash[String, IssueRef]).returns(T::Array[IssueRef]) }
      def blocked_by(refs)
        siblings = consumed_slugs.map do |sibling|
          refs[sibling] || raise(UnresolvedSiblingError, "#{slug} waits on #{sibling}, which the stage has no issue for")
        end
        (siblings + consumed_refs).uniq
      end
    end
  end
end

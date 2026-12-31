# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issue_ref"

module Dev
  module Plan
    # A plan body as the graph reads it: the sections `--check` and
    # `build-node` read by name (plans#104, *a node is a plan*). The four
    # `### Scope` subsections — In, Out, Provides, Consumes — make a body
    # *templated*; a body without them (a bug, a chore, a `--blank` plan)
    # is *opaque*: it builds and orders by edge, but declares no contract
    # to check. `### Amends` is the fifth fixed heading, optional, read by
    # the check alone. Everything else in the body is prose for humans.
    #
    # A stateless parser: `parse` takes the markdown and the repo the body
    # belongs to (a short ref in a Consumes entry — `plans#53`, `#12` — is
    # read against it) and returns the facts; nothing is re-read later.
    class Body
      extend T::Sig

      # The headings, as the template fixes them.
      SCOPE_HEADING = "### Scope"
      IN_HEADING = "#### In"
      OUT_HEADING = "#### Out"
      PROVIDES_HEADING = "#### Provides"
      CONSUMES_HEADING = "#### Consumes"
      AMENDS_HEADING = "### Amends"
      GOAL_HEADING = "## Problem / Opportunity"
      SUCCESS_CRITERIA_HEADING = "## Success criteria"
      ROLLOUT_HEADING = "### Rollout"
      SUBTASKS_HEADING = "## Subtasks"
      TLDR_HEADING = "### TL;DR"
      KEY_DECISIONS_HEADING = "### Key decisions"
      TEMPLATE_HEADINGS = T.let([IN_HEADING, OUT_HEADING, PROVIDES_HEADING, CONSUMES_HEADING].freeze, T::Array[String])

      # `Target repos: owner/a, owner/b` near the top of an org plan: the
      # repos its children may route to.
      TARGET_REPOS_LINE = /^Target repos:(?<repos>.*)$/
      # `Model: <id>` near the top of a node: the agent model its pass is
      # set to when the launch names none (plans#104, *`Dev::Agent`*: the
      # node's `model:` sits under `--model` and over the verb's). Written
      # by the split from the proposal's `model`, read by `build-node`.
      MODEL_LINE = /^Model:(?<id>.*)$/
      # `Champion: @login` under `## Team`: the human the split assigns the
      # plan's nodes to (plans#104, *assignees are ownership*).
      CHAMPION_LINE = /^\s*(?:[-*]\s+)?(?:\*\*)?Champion(?:\*\*)?:\s*@?(?<login>[A-Za-z0-9][A-Za-z0-9-]*)/
      HEADING = /\A(?<level>\#{1,6}) (?<title>.+?)\s*\z/
      LIST_ITEM = /\A\s*[-*] (?<text>.+)\z/
      # A code span anywhere in prose — what a manual node's text is read for.
      CODE_SPAN = /`(?<name>[^`]+)`/
      # A Scope entry's grammar: its name is the leading code span, and the
      # dash follows. Anything else leads to an entry with no name.
      SCOPE_ENTRY = /\A`(?<name>[^`]+)`\s*—/
      FENCE = /\A\s*```/
      # An issue named in prose, as the org writes it: `owner/repo#n`,
      # `repo#n` (same owner), `#n` (same repo) — or its URL.
      REF_IN_PROSE = %r{https://github\.com/[^/\s#]+/[^/\s#]+/issues/\d+|[\w.-]+/[\w.-]+#\d+|[\w.-]+#\d+|(?<=\s|\()#\d+}
      # What the `--check` notice reads as "editing a plan body": an
      # amendment or a rewrite of another issue, named by ref.
      PLAN_EDIT_VERB = /\b(amend|rewrit|rewrote)\w*\b/i
      # An `### Amends` entry the author has made: `… (done 2026-12-18)`.
      DONE_MARK = /\(done [^)]+\)/
      # The Rollout names a human step: the template's `*(human)*` mark or
      # the word itself.
      HUMAN_STEP = /\(human\)|\bhuman\b/i
      # The `## Subtasks` section's marker, the first line under the
      # heading: the state of the plan's decomposition as `dev plan split`
      # writes it (plans#137) — `staged`, a proposal the author reads and
      # applies, or `applied`, the map of each node's slug to its issue.
      # The marker is the one grammar of a stage: a section without it is
      # prose, whatever it holds.
      SUBTASKS_MARKER = /\A<!-- dev-plan:subtasks (?<state>staged|applied) -->\z/
      SUBTASKS_MARKER_TEMPLATE = "<!-- dev-plan:subtasks %<state>s -->"
      STAGED_STATE = "staged"
      APPLIED_STATE = "applied"
      # What GitHub drops from a heading to make its anchor: everything
      # but letters, digits, spaces, hyphens and underscores.
      ANCHOR_DROPPED = /[^\p{L}\p{N}\s_-]/

      # One Provides entry: a contract this plan exposes, `` `name` — what it
      # is ``. The name is the identity the check matches on — across a
      # `blocked_by` edge for a Consumes, and from a root's Provides to a
      # child's for realization — and it is the entry's *leading* code
      # span, followed by the dash. An entry written any other way has no
      # name: the check reports the line, and never guesses a name from
      # its prose or from a code span further in.
      class Contract
        extend T::Sig
        include Dev::ValueEquality::Derived

        sig { returns(T.nilable(String)) }
        attr_reader :name

        sig { returns(String) }
        attr_reader :text

        # @param name [String, nil] the leading backticked name; nil when the entry has none
        # @param text [String] the whole entry as written
        sig { params(name: T.nilable(String), text: String).void }
        def initialize(name:, text:)
          @name = name
          @text = text
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [name, text]
        end
      end

      # One Consumes entry: a contract this plan takes from another issue,
      # `` `name` — <ref> ``. `refs` are the issues the entry names (usually
      # one); `name` is nil for an entry not led by a code span and the
      # dash, which the check can match to nothing.
      class Consumption
        extend T::Sig
        include Dev::ValueEquality::Derived

        sig { returns(T.nilable(String)) }
        attr_reader :name

        sig { returns(T::Array[IssueRef]) }
        attr_reader :refs

        sig { returns(String) }
        attr_reader :text

        # @param name [String, nil] the backticked name
        # @param refs [Array<IssueRef>] the issues the entry names
        # @param text [String] the whole entry as written
        sig { params(name: T.nilable(String), refs: T::Array[IssueRef], text: String).void }
        def initialize(name:, refs:, text:)
          @name = name
          @refs = refs
          @text = text
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [name, refs, text]
        end
      end

      # One `### Amends` entry: an edit this plan made to another plan's
      # body, `<plan> § <anchor> — <what changed> (done <date>)`. Without
      # the done mark it is an edit the author has not made yet.
      class Amendment
        extend T::Sig
        include Dev::ValueEquality::Derived

        sig { returns(String) }
        attr_reader :text

        # @param text [String] the whole entry as written
        sig { params(text: String).void }
        def initialize(text:)
          @text = text
        end

        # @return [Boolean] whether the entry carries its `(done <date>)` mark
        sig { returns(T::Boolean) }
        def done?
          @text.match?(DONE_MARK)
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [text]
        end
      end

      # The body, section by section; built by `parse`.
      #
      # @param text [String] the markdown body
      # @param owner_repo [String] "owner/repo" the body belongs to
      # @param title [String, nil] the H1
      # @param sections [Hash{String => Array<String>}] each heading's
      #   lines, heading excluded, in the order the headings were written
      sig do
        params(
          text: String, owner_repo: String, title: T.nilable(String), sections: T::Hash[String, T::Array[String]],
        ).void
      end
      def initialize(text:, owner_repo:, title:, sections:)
        @text = text
        @owner_repo = owner_repo
        @title = title
        @sections = sections
      end

      sig { returns(String) }
      attr_reader :text

      # @return [String, nil] the H1, which doubles as the issue title
      sig { returns(T.nilable(String)) }
      attr_reader :title

      class << self
        extend T::Sig

        # Read a body. Headings are recognized outside fenced code only; a
        # section is the prose directly under its heading, up to the next
        # heading of any level — a `## Success criteria` whose only content
        # is subheadings is empty.
        #
        # @param text [String] the markdown body
        # @param owner_repo [String] "owner/repo" the body belongs to
        # @return [Body]
        sig { params(text: String, owner_repo: String).returns(Body) }
        def parse(text, owner_repo:)
          sections = T.let({}, T::Hash[String, T::Array[String]])
          current = T.let(nil, T.nilable(T::Array[String]))
          title = T.let(nil, T.nilable(String))
          in_fence = T.let(false, T::Boolean)
          text.each_line(chomp: true) do |line|
            in_fence = !in_fence if line.match?(FENCE)
            heading = in_fence ? nil : HEADING.match(line)
            if heading
              title ||= T.must(heading[:title]) if T.must(heading[:level]).size == 1
              current = sections[line.rstrip] = []
            else
              current&.push(line)
            end
          end
          new(text: text, owner_repo: owner_repo, title: title, sections: sections)
        end

        # The anchor GitHub gives a heading — what a link to the section
        # carries after `#`: lowercase, punctuation dropped, spaces as
        # hyphens (`TL;DR` → `tldr`, `Decision: the unit` → `decision-the-unit`).
        #
        # @param heading [String] a heading line as written, or its title alone
        # @return [String]
        sig { params(heading: String).returns(String) }
        def anchor(heading)
          title = HEADING.match(heading)&.[](:title) || heading
          title.downcase.gsub(ANCHOR_DROPPED, "").strip.tr(" ", "-")
        end
      end

      # Every section by the anchor of its heading, each with the
      # subsections under it — what a link to the anchor lands a reader
      # on, up to the next heading of the same or a higher level. What
      # the push drift report diffs (dev#1079): a node that links
      # `#key-decisions` relies on every decision beneath it. The title
      # is not a section: its anchor is the whole page, the issue itself.
      #
      # @return [Hash{String => String}] anchor → the section as written
      sig { returns(T::Hash[String, String]) }
      def anchored_sections
        @sections.keys.reject { |heading| heading_level(heading) == 1 }
          .to_h { |heading| [self.class.anchor(heading), section_with_subsections(heading)] }
      end

      # The anchors this body links on another issue's page — the parent's
      # sections a node's Background leans on (`Prefill#background` writes
      # the first two): every `https://github.com/<ref's repo>/issues/<n>#<anchor>`.
      #
      # @param ref [IssueRef] the issue whose anchors are read
      # @return [Array<String>] the anchors, in order, each once
      sig { params(ref: IssueRef).returns(T::Array[String]) }
      def anchors_linking(ref)
        link = %r{https://github\.com/#{Regexp.escape(ref.owner_repo)}/issues/#{ref.number}#(?<anchor>[\w-]+)}
        @text.scan(link).flatten.uniq
      end

      # @return [Boolean] whether the four Scope subsections are present
      sig { returns(T::Boolean) }
      def templated?
        TEMPLATE_HEADINGS.all? { |heading| @sections.key?(heading) }
      end

      # @return [String] the Problem / Opportunity section's prose, "" when absent or blank
      sig { returns(String) }
      def goal
        section_text(GOAL_HEADING)
      end

      # @return [String] the Success criteria section's prose, "" when absent or blank
      sig { returns(String) }
      def success_criteria
        section_text(SUCCESS_CRITERIA_HEADING)
      end

      # @return [String] the Scope / In prose
      sig { returns(String) }
      def in_text
        section_text(IN_HEADING)
      end

      # @return [String] the Scope / Out prose
      sig { returns(String) }
      def out_text
        section_text(OUT_HEADING)
      end

      # @return [String] the Rollout prose
      sig { returns(String) }
      def rollout
        section_text(ROLLOUT_HEADING)
      end

      # @return [Array<Contract>] the Provides entries, in order
      sig { returns(T::Array[Contract]) }
      def provides
        list_items(PROVIDES_HEADING).map { |item| Contract.new(name: entry_name(item), text: item) }
      end

      # @return [Array<Consumption>] the Consumes entries, in order
      sig { returns(T::Array[Consumption]) }
      def consumes
        list_items(CONSUMES_HEADING).map { |item| Consumption.new(name: entry_name(item), refs: refs_in(item), text: item) }
      end

      # @return [Array<Amendment>] the `### Amends` entries, in order
      sig { returns(T::Array[Amendment]) }
      def amends
        list_items(AMENDS_HEADING).map { |item| Amendment.new(text: item) }
      end

      # @return [Array<String>] the `Target repos:` line's repos; empty
      #   when the line is absent or blank (no routing restriction)
      sig { returns(T::Array[String]) }
      def target_repos
        match = TARGET_REPOS_LINE.match(@text)
        return [] if match.nil?

        T.must(match[:repos]).gsub(/<!--.*?-->/, "").split(",").map(&:strip).reject(&:empty?)
      end

      # The body with its `Target repos:` line naming the repos given — as
      # the split writes the line from the adopter set the proposal
      # computed (the rollout-partition rule: the set is computed, never
      # remembered). A body without the line has no routing restriction
      # and gains none.
      #
      # @param repos [Array<String>] owner/repo, in order
      # @return [Body]
      sig { params(repos: T::Array[String]).returns(Body) }
      def with_target_repos(repos)
        return self unless TARGET_REPOS_LINE.match?(@text)

        self.class.parse(@text.sub(TARGET_REPOS_LINE, "Target repos: #{repos.join(", ")}"), owner_repo: @owner_repo)
      end

      # @return [String, nil] the `Model:` line's id; nil when the line is
      #   absent or blank (the node rides the launch's or the verb's model)
      sig { returns(T.nilable(String)) }
      def model
        match = MODEL_LINE.match(@text)
        return nil if match.nil?

        id = T.must(match[:id]).gsub(/<!--.*?-->/, "").strip
        id.empty? ? nil : id
      end

      # @return [String, nil] the `Champion:` line's login; nil when the plan names none
      sig { returns(T.nilable(String)) }
      def champion
        CHAMPION_LINE.match(@text)&.[](:login)
      end

      # The anchors GitHub gives this body's headings, the title's among
      # them — what a link into the plan (`<issue url>#key-decisions`)
      # resolves against; a split re-run reads them to decide whether a
      # node's body still stands (`anchors_linking` on the node's side).
      #
      # @return [Array<String>] every heading's anchor, in order
      sig { returns(T::Array[String]) }
      def heading_anchors
        @sections.keys.map { |heading| self.class.anchor(heading) }
      end

      # @return [String] the TL;DR prose, "" when absent or blank
      sig { returns(String) }
      def tldr
        section_text(TLDR_HEADING)
      end

      # The Key decisions with every `#### Decision:` under them, headings
      # kept — the section as a reader sees it, since its content is its
      # subsections (`section_text` would read it as empty).
      #
      # @return [String] "" when absent or blank
      sig { returns(String) }
      def key_decisions
        section_with_subsections(KEY_DECISIONS_HEADING)
      end

      # @return [String, nil] the `## Subtasks` marker's state — `staged`
      #   or `applied`; nil when the section is absent or carries no marker
      sig { returns(T.nilable(String)) }
      def subtasks_state
        subtasks_lines.each do |line|
          state = SUBTASKS_MARKER.match(line.strip)&.[](:state)
          return state if state
        end
        nil
      end

      # @return [Array<String>] the `## Subtasks` section's lines, heading excluded
      sig { returns(T::Array[String]) }
      def subtasks_lines
        (@sections[SUBTASKS_HEADING] || []).dup
      end

      # @return [Boolean] whether a split is staged and unapplied: the
      #   marker says `staged`
      sig { returns(T::Boolean) }
      def staged_subtasks?
        subtasks_state == STAGED_STATE
      end

      # What a manual node has to state: a command (a code span) or an
      # observable end state (Success criteria, or "done when"). The H1 is
      # left out — a title's code span names the deliverable, not the act.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def names_command_or_end_state?
        prose = @text.each_line.reject { |line| line.start_with?("# ") }.join
        prose.match?(CODE_SPAN) || !success_criteria.empty? || prose.match?(/\bdone when\b/i)
      end

      # Whether the title or the In section reads as editing another plan's
      # body: an amend/rewrite verb beside an issue ref. Spec edits are
      # authoring acts recorded under `### Amends`, never nodes.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def reads_as_plan_edit?
        [title || "", in_text].any? { |prose| prose.match?(PLAN_EDIT_VERB) && prose.match?(REF_IN_PROSE) }
      end

      # @return [Boolean] whether the Rollout names a human step
      sig { returns(T::Boolean) }
      def rollout_names_human_step?
        rollout.match?(HUMAN_STEP)
      end

      private

      # @param heading [String] a heading line, as written
      # @return [String] the section's lines joined, blank lines dropped; "" when absent
      sig { params(heading: String).returns(String) }
      def section_text(heading)
        (@sections[heading] || []).map(&:strip).reject(&:empty?).join("\n")
      end

      # A section and the subsections under it, heading lines kept and
      # paragraphs as written: from the heading to the next heading of its
      # level or higher, in written order.
      #
      # @param heading [String] a heading line, as written
      # @return [String] "" when absent or blank
      sig { params(heading: String).returns(String) }
      def section_with_subsections(heading)
        level = heading_level(heading)
        headings = @sections.keys
        start = headings.index(heading)
        return "" if start.nil?

        following = T.must(headings[(start + 1)..]).take_while { |candidate| heading_level(candidate) > level }
        lines = (@sections[heading] || []).dup
        following.each do |subheading|
          lines << "" << subheading
          lines.concat(@sections.fetch(subheading))
        end
        lines.map(&:rstrip).join("\n").gsub(/\n{3,}/, "\n\n").strip
      end

      # @param heading [String] a heading line, as written
      # @return [Integer] how many `#` it opens with
      sig { params(heading: String).returns(Integer) }
      def heading_level(heading)
        T.must(T.must(HEADING.match(heading))[:level]).size
      end

      # @param heading [String] a heading line, as written
      # @return [Array<String>] the section's top-level list items' text
      sig { params(heading: String).returns(T::Array[String]) }
      def list_items(heading)
        (@sections[heading] || []).filter_map { |line| LIST_ITEM.match(line)&.[](:text)&.strip }
      end

      # @param item [String] a Scope list item's text
      # @return [String, nil] its leading backticked name; nil when the
      #   entry does not start with one
      sig { params(item: String).returns(T.nilable(String)) }
      def entry_name(item)
        SCOPE_ENTRY.match(item)&.[](:name)
      end

      # @param item [String] a list item's text
      # @return [Array<IssueRef>] every issue the item names, read against this body's repo
      sig { params(item: String).returns(T::Array[IssueRef]) }
      def refs_in(item)
        item.scan(REF_IN_PROSE).map { |text| IssueRef.parse(T.cast(text, String), default_repo: @owner_repo) }.uniq
      end
    end
  end
end

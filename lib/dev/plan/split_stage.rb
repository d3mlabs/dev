# typed: strict
# frozen_string_literal: true

require_relative "body"
require_relative "draft_header"
require_relative "issue_ref"

module Dev
  module Plan
    # A plan's `## Subtasks` section as `dev plan split` writes and reads
    # it (plans#137, *the stage is the plan's section*): a marker naming
    # the state, then one line per node of the decomposition.
    #
    #     ## Subtasks
    #     <!-- dev-plan:subtasks staged -->
    #     - base: The base — repo d3mlabs/demo
    #     - dependent: The dependent — repo d3mlabs/demo — manual — consumes base, plans#104
    #     - kept: d3mlabs/demo#10 — The node as it stands
    #
    # Under `staged`, a line `- <slug>: <title> — repo <owner/repo>` is a
    # node the apply creates, its further dash-separated facts `manual`,
    # `consumes <slugs and refs>` and `rewrites <ref> @ <updated_at>`
    # (the apply rewrites that node instead, refusing if it moved since);
    # each has a draft file beside the plan with its body. A line
    # `- <slug>: <owner/repo#n> — <title>` is a node as it stands, kept so
    # the map never loses a node. Under `applied`, every line is of the
    # second form: the map of slugs to issues a re-run reconciles by.
    # Nothing in the section is prose; the children carry no identity.
    #
    # A value object: `parse` reads a body, `render` writes the section,
    # `write_into` puts it in a body's text, `order` sorts the entries
    # blockers first.
    class SplitStage
      extend T::Sig

      # A line under the marker is not in the grammar.
      class MalformedError < RuntimeError; end
      # Entries wait on each other in a cycle: none can be created first.
      class CycleError < RuntimeError; end
      # An entry's `consumes` names a slug the section does not hold.
      class UnresolvedSiblingError < RuntimeError; end

      SLUG = DraftHeader::SLUG
      OWNER_REPO = %r{[\w.-]+/[\w.-]+}
      # `- slug: owner/repo#n — title`: a node as it stands.
      MAPPING_LINE = /\A(?<slug>#{SLUG.source}): (?<ref>#{OWNER_REPO.source}#\d+) — (?<title>.+)\z/
      # `- slug: title — repo owner/repo[ — fact]*`: a node to create or rewrite.
      ENTRY_LINE = /\A(?<slug>#{SLUG.source}): (?<title>.+?) — repo (?<repo>#{OWNER_REPO.source})(?<facts>(?: — [^—]+)*)\z/
      REWRITES_FACT = /\Arewrites (?<ref>\S+) @ (?<updated_at>\S+)\z/
      CONSUMES_FACT = /\Aconsumes (?<names>.+)\z/
      MANUAL_FACT = "manual"
      FACT_SEPARATOR = " — "

      # A node the apply creates, or rewrites when `rewrites` names one.
      class Entry < T::Struct
        extend T::Sig

        const :slug, String
        const :title, String
        # @return [String] "owner/repo" the node routes to
        const :repo, String
        const :manual, T::Boolean
        # @return [Array<String>] the slugs of the siblings its Consumes name
        const :consumes, T::Array[String]
        # @return [Array<IssueRef>] the issues outside the stage its Consumes name
        const :consumed_refs, T::Array[IssueRef]
        # @return [IssueRef, nil] the existing node the entry rewrites
        const :rewrites, T.nilable(IssueRef)
        # @return [String, nil] that node's `updated_at` when staged — the apply's conflict guard
        const :rewrites_at, T.nilable(String)

        # @return [String] the section's line, dash-less
        sig { returns(String) }
        def render
          facts = ["#{title} — repo #{repo}"]
          facts << MANUAL_FACT if manual
          names = consumes + consumed_refs.map { |ref| ref.relative_to(repo) }
          facts << "consumes #{names.join(", ")}" unless names.empty?
          facts << "rewrites #{rewrites} @ #{rewrites_at}" if rewrites
          "#{slug}: #{facts.join(FACT_SEPARATOR)}"
        end
      end

      # A node as it stands: the slug's issue.
      class Mapping < T::Struct
        extend T::Sig

        const :slug, String
        const :ref, IssueRef
        const :title, String

        # @return [String] the section's line, dash-less
        sig { returns(String) }
        def render
          "#{slug}: #{ref} — #{title}"
        end
      end

      # @return [String] `staged` or `applied`
      sig { returns(String) }
      attr_reader :state

      # @return [Array<Mapping>] the nodes as they stand
      sig { returns(T::Array[Mapping]) }
      attr_reader :mappings

      # @return [Array<Entry>] the nodes to create or rewrite; none when applied
      sig { returns(T::Array[Entry]) }
      attr_reader :entries

      # @param state [String] `staged` or `applied`
      # @param mappings [Array<Mapping>]
      # @param entries [Array<Entry>]
      sig { params(state: String, mappings: T::Array[Mapping], entries: T::Array[Entry]).void }
      def initialize(state:, mappings:, entries: [])
        @state = state
        @mappings = mappings
        @entries = entries
      end

      class << self
        extend T::Sig

        # Read a body's `## Subtasks` section.
        #
        # @param body [Body] the plan's body
        # @return [SplitStage, nil] nil when the section is absent or carries no marker
        # @raise [MalformedError] a line under the marker outside the grammar
        sig { params(body: Body).returns(T.nilable(SplitStage)) }
        def parse(body)
          state = body.subtasks_state
          return nil if state.nil?

          mappings = T.let([], T::Array[Mapping])
          entries = T.let([], T::Array[Entry])
          body.subtasks_lines.each do |line|
            item = Body::LIST_ITEM.match(line)&.[](:text)&.strip
            next if item.nil?

            if (mapping = MAPPING_LINE.match(item))
              mappings << Mapping.new(slug: T.must(mapping[:slug]), ref: qualified(T.must(mapping[:ref]), item), title: T.must(mapping[:title]).strip)
            elsif state == Body::STAGED_STATE && (entry = ENTRY_LINE.match(item))
              entries << entry_of(entry, item)
            else
              raise MalformedError, "`#{Body::SUBTASKS_HEADING}` line \"- #{item}\" is not a node line dev writes"
            end
          end
          new(state: state, mappings: mappings, entries: entries)
        end

        private

        # @param match [MatchData] an `ENTRY_LINE` match
        # @param item [String] the line, for the message
        # @return [Entry]
        # @raise [MalformedError] a fact outside the grammar
        sig { params(match: MatchData, item: String).returns(Entry) }
        def entry_of(match, item)
          repo = T.must(match[:repo])
          manual = T.let(false, T::Boolean)
          consumes = T.let([], T::Array[String])
          consumed_refs = T.let([], T::Array[IssueRef])
          rewrites = T.let(nil, T.nilable(IssueRef))
          rewrites_at = T.let(nil, T.nilable(String))
          T.must(match[:facts]).split(FACT_SEPARATOR).map(&:strip).reject(&:empty?).each do |fact|
            if fact == MANUAL_FACT
              manual = true
            elsif (rewrite = REWRITES_FACT.match(fact))
              rewrites = qualified(T.must(rewrite[:ref]), item)
              rewrites_at = T.must(rewrite[:updated_at])
            elsif (consumed = CONSUMES_FACT.match(fact))
              T.must(consumed[:names]).split(",").map(&:strip).each do |name|
                name.include?("#") ? consumed_refs << ref_of(name, repo, item) : consumes << slug_of(name, item)
              end
            else
              raise MalformedError, "`#{Body::SUBTASKS_HEADING}` line \"- #{item}\" carries \"#{fact}\", not a fact dev writes"
            end
          end
          Entry.new(
            slug: T.must(match[:slug]), title: T.must(match[:title]).strip, repo: repo, manual: manual,
            consumes: consumes, consumed_refs: consumed_refs, rewrites: rewrites, rewrites_at: rewrites_at,
          )
        end

        # @return [IssueRef] a ref written `owner/repo#n`
        # @raise [MalformedError]
        sig { params(text: String, item: String).returns(IssueRef) }
        def qualified(text, item)
          match = IssueRef::QUALIFIED.match(text)
          raise MalformedError, "`#{Body::SUBTASKS_HEADING}` line \"- #{item}\" names #{text.inspect}, not an owner/repo#n ref" if match.nil?

          IssueRef.new(owner_repo: T.must(match[:owner_repo]), number: Integer(T.must(match[:number])))
        end

        # @return [IssueRef] a consumed ref, read in the entry's repo
        # @raise [MalformedError]
        sig { params(text: String, repo: String, item: String).returns(IssueRef) }
        def ref_of(text, repo, item)
          IssueRef.parse(text, default_repo: repo)
        rescue IssueRef::MalformedError => e
          raise MalformedError, "`#{Body::SUBTASKS_HEADING}` line \"- #{item}\": #{e.message}"
        end

        # @return [String] a consumed slug
        # @raise [MalformedError]
        sig { params(text: String, item: String).returns(String) }
        def slug_of(text, item)
          raise MalformedError, "`#{Body::SUBTASKS_HEADING}` line \"- #{item}\" consumes #{text.inspect}, neither a slug nor a ref" unless text.match?(/\A#{SLUG.source}\z/)

          text
        end
      end

      sig { returns(T::Boolean) }
      def staged?
        @state == Body::STAGED_STATE
      end

      sig { returns(T::Boolean) }
      def applied?
        @state == Body::APPLIED_STATE
      end

      # The nodes the section knows the issue of: the mappings, and the
      # entries that rewrite one.
      #
      # @return [Hash{String => IssueRef}] by slug
      sig { returns(T::Hash[String, IssueRef]) }
      def map
        known = @mappings.to_h { |mapping| [mapping.slug, mapping.ref] }
        @entries.each { |entry| known[entry.slug] = T.must(entry.rewrites) if entry.rewrites }
        known
      end

      # @return [Array<String>] every slug the section lists
      sig { returns(T::Array[String]) }
      def slugs
        @mappings.map(&:slug) + @entries.map(&:slug)
      end

      # The section as written: heading, marker, the nodes as they stand,
      # then the entries.
      #
      # @return [String]
      sig { returns(String) }
      def render
        lines = [Body::SUBTASKS_HEADING, format(Body::SUBTASKS_MARKER_TEMPLATE, state: @state)]
        (@mappings + @entries).each { |item| lines << "- #{item.render}" }
        lines.join("\n") + "\n"
      end

      # A body's text with this section in place of its `## Subtasks` — up
      # to the next heading of any level — or appended when it has none.
      #
      # @param body_text [String] the markdown body
      # @return [String]
      sig { params(body_text: String).returns(String) }
      def write_into(body_text)
        section = /^#{Regexp.escape(Body::SUBTASKS_HEADING)}[ \t]*\n(?:(?!#)[^\n]*\n)*/
        written = body_text.match?(section) ? body_text.sub(section, "#{render}\n") : "#{body_text.rstrip}\n\n#{render}"
        "#{written.rstrip}\n"
      end

      # The section once every entry is a node: each entry a mapping to
      # the issue the apply gave it, the mappings kept.
      #
      # @param refs [Hash{String => IssueRef}] each entry's issue, by slug
      # @return [SplitStage]
      # @raise [KeyError] an entry without an issue
      sig { params(refs: T::Hash[String, IssueRef]).returns(SplitStage) }
      def applied(refs)
        applied = @entries.map { |entry| Mapping.new(slug: entry.slug, ref: refs.fetch(entry.slug), title: entry.title) }
        self.class.new(state: Body::APPLIED_STATE, mappings: @mappings + applied)
      end

      # The order the entries are created in: an entry after every entry
      # its Consumes name (Kahn's algorithm, ties by slug). A consumed
      # mapping is a node already; it orders nothing.
      #
      # @return [Array<Entry>]
      # @raise [UnresolvedSiblingError] when a Consumes names a slug the section lacks
      # @raise [CycleError]
      sig { returns(T::Array[Entry]) }
      def order
        by_slug = @entries.to_h { |entry| [entry.slug, entry] }
        known = slugs
        waits = @entries.to_h do |entry|
          missing = entry.consumes.reject { |slug| known.include?(slug) }
          raise UnresolvedSiblingError, "#{entry.slug} consumes #{missing.join(", ")}, not in `#{Body::SUBTASKS_HEADING}`" unless missing.empty?

          [entry.slug, entry.consumes.select { |slug| by_slug.key?(slug) }]
        end
        ordered = T.let([], T::Array[Entry])
        until waits.empty?
          ready = waits.keys.select { |slug| T.must(waits[slug]).empty? }.sort
          raise CycleError, "the entries wait on each other in a cycle: #{waits.keys.sort.join(", ")}" if ready.empty?

          ready.each do |slug|
            ordered << by_slug.fetch(slug)
            waits.delete(slug)
            waits.each_value { |slugs| slugs.delete(slug) }
          end
        end
        ordered
      end
    end
  end
end

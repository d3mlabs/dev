# typed: strict
# frozen_string_literal: true

require "json"
require_relative "draft_header"
require_relative "issue_ref"
require_relative "workspace"

module Dev
  module Plan
    # What the split's agent pass proposes (plans#104, *a node is a plan*):
    # one entry per node, each the facts a templated body is rendered from
    # — slug, title, repo, goal, success criteria, In, Out, Provides,
    # Consumes — plus the amendments the decomposition found it needs of
    # other plans, and the repos its nodes reach. A dependency is a
    # Consumes entry naming a Provides entry of the node it waits on, by
    # its position in the proposal or by ref for an issue outside it; the
    # edge is derived from it, never stated apart. The slug is the node's
    # name in the plan's `## Subtasks` and the key a re-run reconciles by
    # (plans#137); an entry without one is named from its title.
    #
    # `parse` reads the agent's output — the one JSON object in it — and
    # what it finds wrong has one of three owners. What dev can put right
    # with nothing lost is **adjusted** and reported: a title past GitHub's
    # limit, a slug that is not one, a `near` that names nothing. What
    # only the agent can supply — a field it left empty, a sibling named
    # by its index in prose, a dependency on nothing — is a **repair**:
    # the reading stops with every repair named, so one round puts them
    # all right. What the plan's author must change is an `Amendment`,
    # and the split refuses until the author has made it. An output with
    # no proposal in it is `MalformedError`: nothing to adjust or repair.
    class SplitProposal
      extend T::Sig

      # The output holds no proposal: no JSON object, not an object, no
      # nodes, a node that is not one.
      class MalformedError < RuntimeError; end

      # A finding of the reading about one field, with the owner of its fix.
      class Finding < T::Struct
        extend T::Sig

        # Who puts it right.
        class Disposition < T::Enum
          enums do
            # dev did, with nothing lost; the operator is told.
            Adjusted = new
            # the agent must; the round goes back with it.
            Repair = new
          end
        end

        const :disposition, Disposition
        const :text, String

        sig { returns(T::Boolean) }
        def adjusted?
          disposition == Disposition::Adjusted
        end

        sig { returns(T::Boolean) }
        def repair?
          disposition == Disposition::Repair
        end

        sig { returns(String) }
        def to_s
          text
        end
      end

      # The proposal needs the agent: every repair the reading found.
      class RepairError < RuntimeError
        extend T::Sig

        sig { returns(T::Array[Finding]) }
        attr_reader :findings

        sig { params(findings: T::Array[Finding]).void }
        def initialize(findings)
          @findings = findings
          super(findings.join("; "))
        end
      end

      # GitHub's issue title limit. A title past it is cut, never refused:
      # the round is the agent's five minutes, and the cut is dev's to make.
      TITLE_LIMIT = 256
      # Where an overlong title is cut by preference: the last clause
      # boundary at or before the limit, when it leaves more than half.
      CLAUSE_BOUNDARIES = T.let([" — ", ": ", "; "].freeze, T::Array[String])
      OWNER_REPO = %r{\A[\w.-]+/[\w.-]+\z}
      # A slug as the section writes it: lowercase letters, digits and
      # hyphens, a letter first — never a number, which would read as a ref.
      SLUG = /\A#{DraftHeader::SLUG.source}\z/
      # Prose naming a sibling by its place in the proposal — `node 3`,
      # `nodes 0–6` — a number that means nothing once the issues exist.
      # A sibling is named through "near" or "consumes", and the draft
      # writes its ref.
      SIBLING_BY_INDEX = /\bnodes?\s+\d+(?:\s*[,–-]\s*\d+)*/i

      # One Consumes entry: `name` is a Provides entry of `from` — the index
      # of another node of this proposal, or the ref of an issue outside it.
      class Consumption < T::Struct
        const :name, String
        const :from, T.any(Integer, IssueRef)
      end

      # One Provides entry: `` `name` — text ``.
      class Contract < T::Struct
        const :name, String
        const :text, String
      end

      # An edit another plan's body needs before this decomposition holds:
      # the plan, the section (by anchor) and what it must say instead.
      # Never a node — an `### Amends` entry the author makes first.
      class Amendment < T::Struct
        extend T::Sig

        const :plan, IssueRef
        const :anchor, String
        const :change, String

        # @return [String] the entry as the author writes it, less its done mark
        sig { returns(String) }
        def to_s
          "#{plan} § #{anchor} — #{change}"
        end
      end

      # One node as proposed.
      class Entry < T::Struct
        # @return [String] the node's name in the plan's `## Subtasks`
        const :slug, String
        const :title, String
        const :repo, String
        const :manual, T::Boolean
        const :model, T.nilable(String)
        const :goal, String
        const :success_criteria, T::Array[String]
        const :in_text, String
        const :out_text, String
        # @return [Array<Integer>] the siblings Out names as touching nearby
        const :near, T::Array[Integer]
        const :provides, T::Array[Contract]
        const :consumes, T::Array[Consumption]
        # @return [String, nil] markdown the node's Tech design carries after Scope
        const :design, T.nilable(String)
      end

      sig { returns(T::Array[Entry]) }
      attr_reader :entries

      sig { returns(T::Array[Amendment]) }
      attr_reader :amends

      # @return [Array<String>] the repos the nodes reach, owner/repo, as
      #   the proposal computed the adopter set the plan's Rollout says is
      #   found at split time; empty when the proposal names none, and the
      #   nodes route within the plan's `Target repos:` as it stands
      sig { returns(T::Array[String]) }
      attr_reader :target_repos

      # @return [Array<Finding>] what dev adjusted, for the operator; a
      #   proposal in hand has no repairs (they raise)
      sig { returns(T::Array[Finding]) }
      attr_reader :findings

      # @param entries [Array<Entry>]
      # @param amends [Array<Amendment>]
      # @param target_repos [Array<String>]
      # @param findings [Array<Finding>]
      sig do
        params(entries: T::Array[Entry], amends: T::Array[Amendment], target_repos: T::Array[String], findings: T::Array[Finding]).void
      end
      def initialize(entries:, amends:, target_repos: [], findings: [])
        @entries = entries
        @amends = amends
        @target_repos = target_repos
        @findings = findings
      end

      class << self
        extend T::Sig

        # Read the agent's output.
        #
        # @param output [String] the agent's final text
        # @param default_repo [String] "owner/repo" a node without a repo, and a bare ref, belongs to
        # @param default_org [String, nil] the owner `repo#n` expands under
        # @return [SplitProposal]
        # @raise [MalformedError] no proposal in the output
        # @raise [RepairError] a proposal the agent must repair
        sig { params(output: String, default_repo: String, default_org: T.nilable(String)).returns(SplitProposal) }
        def parse(output, default_repo:, default_org: nil)
          Reader.new(default_repo: default_repo, default_org: default_org).read(output)
        end
      end

      # One reading of one output: the findings gather as the fields are
      # read, a field the agent must repair reads as a placeholder so the
      # rest is read too, and the proposal is built only when no repair
      # is among them.
      class Reader
        extend T::Sig

        sig { params(default_repo: String, default_org: T.nilable(String)).void }
        def initialize(default_repo:, default_org:)
          @default_repo = default_repo
          @default_org = default_org
          @findings = T.let([], T::Array[Finding])
        end

        # @param output [String] the agent's final text
        # @return [SplitProposal]
        # @raise [MalformedError, RepairError]
        sig { params(output: String).returns(SplitProposal) }
        def read(output)
          data = object_in(output)
          nodes = data["nodes"]
          raise MalformedError, "the proposal lists no nodes (\"nodes\" must be a non-empty array)" unless nodes.is_a?(Array) && !nodes.empty?

          entries = unique_slugs(nodes.each_with_index.map { |node, index| entry(node, index, nodes.size) })
          amends = amendments(data["amends"])
          target_repos = target_repos(data["target_repos"])
          repairs = @findings.select(&:repair?)
          raise RepairError, repairs unless repairs.empty?

          SplitProposal.new(entries: entries, amends: amends, target_repos: target_repos, findings: @findings)
        end

        private

        # @return [String] a placeholder, so the reading goes on
        sig { params(text: String).returns(String) }
        def repair(text)
          @findings << Finding.new(disposition: Finding::Disposition::Repair, text: text)
          ""
        end

        sig { params(text: String).void }
        def adjusted(text)
          @findings << Finding.new(disposition: Finding::Disposition::Adjusted, text: text)
        end

        # @param output [String]
        # @return [Hash] the one JSON object the output carries
        # @raise [MalformedError]
        sig { params(output: String).returns(T::Hash[String, T.untyped]) }
        def object_in(output)
          json = output[/\{.*\}/m]
          raise MalformedError, "the output carries no JSON object" if json.nil?

          data = JSON.parse(json)
          raise MalformedError, "the proposal is not a JSON object" unless data.is_a?(Hash)

          data
        rescue JSON::ParserError => e
          raise MalformedError, "the proposal is not valid JSON: #{e.message}"
        end

        # @param node [Object] one element of `nodes`
        # @param index [Integer] its position
        # @param count [Integer] how many nodes there are
        # @return [Entry]
        # @raise [MalformedError] a node that is not an object
        sig { params(node: T.untyped, index: Integer, count: Integer).returns(Entry) }
        def entry(node, index, count)
          raise MalformedError, "node #{index} is not an object" unless node.is_a?(Hash)

          full_title = text(node, "title", "node #{index}")
          title = fit_title(full_title)
          where = title.empty? ? "node #{index}" : "node #{index} (#{title.inspect})"
          goal = text(node, "goal", where)
          if title != full_title
            adjusted(
              "node #{index}'s title was #{full_title.size} characters — cut to #{title.size} at a #{title.size == TITLE_LIMIT ? "word" : "clause"}; " \
                "the full title opens its goal",
            )
            goal = "#{full_title}\n\n#{goal}"
          end

          Entry.new(
            slug: slug(node["slug"], title, where),
            title: title,
            repo: repo(node["repo"], where),
            manual: node["manual"] == true,
            model: model(node["model"], where),
            goal: goal,
            success_criteria: texts(node, "success_criteria", where),
            in_text: text(node, "in", where),
            out_text: text(node, "out", where),
            near: near(node["near"], index, count, where),
            provides: contracts(node["provides"], where),
            consumes: consumptions(node["consumes"], index, count, where),
            design: optional_text(node, "design", where),
          )
        end

        # A title within the limit: as written; past it, cut at the last
        # clause boundary at or before the limit when that leaves more than
        # half, else at the last word, trailing punctuation dropped.
        sig { params(title: String).returns(String) }
        def fit_title(title)
          return title if title.size <= TITLE_LIMIT

          head = T.must(title[0, TITLE_LIMIT + 1])
          clause = CLAUSE_BOUNDARIES.filter_map { |boundary| head.rindex(boundary) }.max
          cut = clause && clause > TITLE_LIMIT / 2 ? clause : (head.rindex(" ") || TITLE_LIMIT)
          T.must(head[0, cut]).rstrip.sub(/[[:punct:]\s]+\z/, "")
        end

        # The slug as given when it is one; else made from it, or from the
        # title when nothing can be made of it — adjusted either way.
        #
        # @param value [Object] the node's "slug", if any
        # @param title [String] what an absent slug is made from
        sig { params(value: T.untyped, title: String, where: String).returns(String) }
        def slug(value, title, where)
          return Workspace.slugify(title) if value.nil? || value == ""
          return value if value.is_a?(String) && value.match?(SLUG)

          made = value.to_s.match?(/[a-z]/i) ? Workspace.slugify(value.to_s) : ""
          made = Workspace.slugify(title) unless made.match?(SLUG)
          adjusted("#{where}'s slug #{value.inspect} is not lowercase letters, digits and hyphens — written as #{made.inspect}")
          made
        end

        # A slug two entries share is the first's; the later carries its
        # index, so the reconciliation key stays one per node.
        sig { params(entries: T::Array[Entry]).returns(T::Array[Entry]) }
        def unique_slugs(entries)
          seen = T.let({}, T::Hash[String, Integer])
          entries.each_with_index.map do |entry, index|
            first = seen[entry.slug]
            if first.nil?
              seen[entry.slug] = index
              next entry
            end

            made = "#{entry.slug}-#{index}"
            adjusted("node #{index} (#{entry.title.inspect})'s slug #{entry.slug.inspect} is node #{first}'s — written as #{made.inspect}")
            entry.with(slug: made)
          end
        end

        sig { params(value: T.untyped, where: String).returns(String) }
        def repo(value, where)
          return @default_repo if value.nil? || value == ""
          return value if value.is_a?(String) && value.match?(OWNER_REPO)

          repair("#{where}'s repo must be owner/repo, not #{value.inspect}")
        end

        # "model" is a string or nothing; anything else is dropped.
        sig { params(value: T.untyped, where: String).returns(T.nilable(String)) }
        def model(value, where)
          return nil if value.nil? || value == ""
          return prose(value.strip, "model", where) if value.is_a?(String)

          adjusted("#{where}'s \"model\" #{value.inspect} is not a model id — dropped")
          nil
        end

        sig { params(node: T::Hash[String, T.untyped], key: String, where: String).returns(String) }
        def text(node, key, where)
          value = node[key]
          return repair("#{where} lacks a non-empty #{key.inspect}") unless value.is_a?(String) && !value.strip.empty?

          prose(value.strip, key, where)
        end

        sig { params(node: T::Hash[String, T.untyped], key: String, where: String).returns(T.nilable(String)) }
        def optional_text(node, key, where)
          value = node[key]
          return nil if value.nil? || value == ""
          return repair("#{where}'s #{key.inspect} must be a string") unless value.is_a?(String)

          prose(value.strip, key, where)
        end

        sig { params(node: T::Hash[String, T.untyped], key: String, where: String).returns(T::Array[String]) }
        def texts(node, key, where)
          value = node[key]
          unless value.is_a?(Array) && !value.empty? && value.all? { |item| item.is_a?(String) && !item.strip.empty? }
            repair("#{where} lacks a non-empty #{key.inspect} list of strings")
            return []
          end

          value.map { |item| prose(item.strip, key, where) }
        end

        # @param value [String] a field's text
        # @return [String] the text, when it names no sibling by index
        sig { params(value: String, key: String, where: String).returns(String) }
        def prose(value, key, where)
          named = SIBLING_BY_INDEX.match(value)
          return value if named.nil?

          repair("#{where}'s #{key.inspect} names a sibling by its index (#{named[0].inspect}) — a sibling belongs in \"near\" or \"consumes\"")
        end

        # "near" names siblings; an item that names none — the node itself,
        # a number out of range, not a number — is dropped.
        sig { params(value: T.untyped, index: Integer, count: Integer, where: String).returns(T::Array[Integer]) }
        def near(value, index, count, where)
          return [] if value.nil?
          unless value.is_a?(Array)
            repair("#{where}'s \"near\" must be a list of node indices")
            return []
          end

          value.filter_map do |item|
            problem = index_problem(item, index, count)
            next item if problem.nil?

            adjusted("#{where} near names #{problem} — dropped")
            nil
          end
        end

        # @return [String, nil] what is wrong with the item as a sibling's index, if anything
        sig { params(item: T.untyped, index: Integer, count: Integer).returns(T.nilable(String)) }
        def index_problem(item, index, count)
          return "#{item.inspect}, not a node index (0 to #{count - 1})" unless item.is_a?(Integer) && item.between?(0, count - 1)
          return "the node itself" if item == index

          nil
        end

        sig { params(value: T.untyped, where: String).returns(T::Array[Contract]) }
        def contracts(value, where)
          unless value.is_a?(Array) && !value.empty?
            repair("#{where} lacks a non-empty \"provides\" list")
            return []
          end

          value.filter_map do |item|
            unless item.is_a?(Hash)
              repair("#{where} has a provides entry that is not {\"name\", \"text\"}")
              next nil
            end

            Contract.new(name: text(item, "name", "#{where} provides"), text: text(item, "text", "#{where} provides"))
          end
        end

        # A dependency the agent states wrongly is the agent's to restate:
        # a `from` that names nothing, the node itself, or no issue.
        sig { params(value: T.untyped, index: Integer, count: Integer, where: String).returns(T::Array[Consumption]) }
        def consumptions(value, index, count, where)
          return [] if value.nil?
          unless value.is_a?(Array)
            repair("#{where}'s \"consumes\" must be a list")
            return []
          end

          value.filter_map do |item|
            unless item.is_a?(Hash)
              repair("#{where} has a consumes entry that is not {\"name\", \"from\"}")
              next nil
            end

            from = consumed(item["from"], index, count, "#{where} consumes")
            next nil if from.nil?

            Consumption.new(name: text(item, "name", "#{where} consumes"), from: from)
          end
        end

        # @return [Integer, IssueRef, nil] the node index or the ref; nil with a repair recorded
        sig { params(from: T.untyped, index: Integer, count: Integer, where: String).returns(T.nilable(T.any(Integer, IssueRef))) }
        def consumed(from, index, count, where)
          if from.is_a?(Integer)
            problem = index_problem(from, index, count)
            return from if problem.nil?

            repair("#{where} names #{problem}")
            return nil
          end

          ref(from, where)
        end

        # @return [IssueRef, nil] the ref; nil with a repair recorded
        sig { params(value: T.untyped, where: String).returns(T.nilable(IssueRef)) }
        def ref(value, where)
          unless value.is_a?(String)
            repair("#{where} names #{value.inspect}, not a node index or an issue ref")
            return nil
          end

          IssueRef.parse(value, default_repo: @default_repo, default_org: @default_org)
        rescue IssueRef::MalformedError => e
          repair("#{where}: #{e.message}")
          nil
        end

        sig { params(value: T.untyped).returns(T::Array[String]) }
        def target_repos(value)
          return [] if value.nil?
          unless value.is_a?(Array)
            repair("\"target_repos\" must be a list of owner/repo")
            return []
          end

          value.filter_map do |item|
            next item if item.is_a?(String) && item.match?(OWNER_REPO)

            repair("\"target_repos\" names #{item.inspect}, not owner/repo")
            nil
          end
        end

        sig { params(value: T.untyped).returns(T::Array[Amendment]) }
        def amendments(value)
          return [] if value.nil?
          unless value.is_a?(Array)
            repair("\"amends\" must be a list of {\"plan\", \"anchor\", \"change\"}")
            return []
          end

          value.filter_map do |item|
            unless item.is_a?(Hash)
              repair("an amends entry is not {\"plan\", \"anchor\", \"change\"}")
              next nil
            end

            plan = ref(item["plan"], "amends")
            anchor = text(item, "anchor", "amends")
            change = text(item, "change", "amends")
            next nil if plan.nil?

            Amendment.new(plan: plan, anchor: anchor, change: change)
          end
        end
      end
    end
  end
end

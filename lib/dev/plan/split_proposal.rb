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
    # other plans. A dependency is a Consumes entry naming a Provides
    # entry of the node it waits on, by its position in the proposal or
    # by ref for an issue outside it; the edge is derived from it, never
    # stated apart. The slug is the node's name in the plan's
    # `## Subtasks` and the key a re-run reconciles by (plans#137); an
    # entry without one is named from its title.
    #
    # A stateless parser: `parse` reads the agent's output — the one JSON
    # object in it — and refuses anything the template could not be
    # rendered from, naming the entry and the field, so one repair round
    # can carry the refusal back to the agent.
    class SplitProposal
      extend T::Sig

      # The output holds no proposal, or one the template cannot be
      # rendered from.
      class MalformedError < RuntimeError; end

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

      # @return [Array<String>] what the parser adjusted rather than refused,
      #   for the operator: a title cut to the limit
      sig { returns(T::Array[String]) }
      attr_reader :notes

      # @param entries [Array<Entry>]
      # @param amends [Array<Amendment>]
      # @param target_repos [Array<String>]
      # @param notes [Array<String>]
      sig do
        params(entries: T::Array[Entry], amends: T::Array[Amendment], target_repos: T::Array[String], notes: T::Array[String]).void
      end
      def initialize(entries:, amends:, target_repos: [], notes: [])
        @entries = entries
        @amends = amends
        @target_repos = target_repos
        @notes = notes
      end

      class << self
        extend T::Sig

        # Read the agent's output.
        #
        # @param output [String] the agent's final text
        # @param default_repo [String] "owner/repo" a node without a repo, and a bare ref, belongs to
        # @param default_org [String, nil] the owner `repo#n` expands under
        # @return [SplitProposal]
        # @raise [MalformedError]
        sig { params(output: String, default_repo: String, default_org: T.nilable(String)).returns(SplitProposal) }
        def parse(output, default_repo:, default_org: nil)
          data = object_in(output)
          nodes = data["nodes"]
          raise MalformedError, "the proposal lists no nodes (\"nodes\" must be a non-empty array)" unless nodes.is_a?(Array) && !nodes.empty?

          notes = T.let([], T::Array[String])
          entries = nodes.each_with_index.map { |node, index| entry(node, index, nodes.size, default_repo, default_org, notes) }
          slugs = entries.map(&:slug)
          duplicate = slugs.find { |slug| slugs.count(slug) > 1 }
          raise MalformedError, "two nodes share the slug #{duplicate.inspect} — slugs are the reconciliation key" if duplicate

          new(
            entries: entries, amends: amendments(data["amends"], default_repo, default_org),
            target_repos: target_repos(data["target_repos"]), notes: notes,
          )
        end

        private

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
        # @param notes [Array<String>] where a cut title is recorded
        # @return [Entry]
        # @raise [MalformedError]
        sig do
          params(
            node: T.untyped, index: Integer, count: Integer, default_repo: String, default_org: T.nilable(String), notes: T::Array[String],
          ).returns(Entry)
        end
        def entry(node, index, count, default_repo, default_org, notes)
          raise MalformedError, "node #{index} is not an object" unless node.is_a?(Hash)

          where = "node #{index}"
          full_title = text(node, "title", where)
          title = fit_title(full_title)
          goal = text(node, "goal", where)
          if title != full_title
            notes << "#{where}'s title was #{full_title.size} characters — cut to #{title.size} at a #{title.size == TITLE_LIMIT ? "word" : "clause"}; " \
              "the full title opens its goal"
            goal = "#{full_title}\n\n#{goal}"
          end

          where = "node #{index} (#{title.inspect})"
          Entry.new(
            slug: slug(node["slug"], title, where),
            title: title,
            repo: repo(node["repo"], default_repo, where),
            manual: node["manual"] == true,
            model: optional_text(node, "model", where),
            goal: goal,
            success_criteria: texts(node, "success_criteria", where),
            in_text: text(node, "in", where),
            out_text: text(node, "out", where),
            near: indices(node["near"], index, count, "#{where} near"),
            provides: contracts(node["provides"], where),
            consumes: consumptions(node["consumes"], index, count, where, default_repo, default_org),
            design: optional_text(node, "design", where),
          )
        end

        # A title within the limit: as written; past it, cut at the last
        # clause boundary at or before the limit when that leaves more than
        # half, else at the last word, trailing punctuation dropped.
        #
        # @param title [String]
        # @return [String]
        sig { params(title: String).returns(String) }
        def fit_title(title)
          return title if title.size <= TITLE_LIMIT

          head = T.must(title[0, TITLE_LIMIT + 1])
          clause = CLAUSE_BOUNDARIES.filter_map { |boundary| head.rindex(boundary) }.max
          cut = clause && clause > TITLE_LIMIT / 2 ? clause : (head.rindex(" ") || TITLE_LIMIT)
          T.must(head[0, cut]).rstrip.sub(/[[:punct:]\s]+\z/, "")
        end

        # @param value [Object] the node's "slug", if any
        # @param title [String] what an absent slug is made from
        # @return [String]
        # @raise [MalformedError] a slug that is not lowercase letters, digits and hyphens
        sig { params(value: T.untyped, title: String, where: String).returns(String) }
        def slug(value, title, where)
          return Workspace.slugify(title) if value.nil? || value == ""
          raise MalformedError, "#{where}'s slug must be lowercase letters, digits and hyphens, not #{value.inspect}" unless value.is_a?(String) && value.match?(SLUG)

          value
        end

        sig { params(value: T.untyped, default_repo: String, where: String).returns(String) }
        def repo(value, default_repo, where)
          return default_repo if value.nil? || value == ""
          raise MalformedError, "#{where}'s repo must be owner/repo, not #{value.inspect}" unless value.is_a?(String) && value.match?(OWNER_REPO)

          value
        end

        sig { params(node: T::Hash[String, T.untyped], key: String, where: String).returns(String) }
        def text(node, key, where)
          value = node[key]
          raise MalformedError, "#{where} lacks a non-empty #{key.inspect}" unless value.is_a?(String) && !value.strip.empty?

          prose(value.strip, key, where)
        end

        sig { params(node: T::Hash[String, T.untyped], key: String, where: String).returns(T.nilable(String)) }
        def optional_text(node, key, where)
          value = node[key]
          return nil if value.nil? || value == ""
          raise MalformedError, "#{where}'s #{key.inspect} must be a string" unless value.is_a?(String)

          prose(value.strip, key, where)
        end

        sig { params(node: T::Hash[String, T.untyped], key: String, where: String).returns(T::Array[String]) }
        def texts(node, key, where)
          value = node[key]
          unless value.is_a?(Array) && !value.empty? && value.all? { |item| item.is_a?(String) && !item.strip.empty? }
            raise MalformedError, "#{where} lacks a non-empty #{key.inspect} list of strings"
          end

          value.map { |item| prose(item.strip, key, where) }
        end

        # @param value [String] a field's text
        # @return [String] the text, when it names no sibling by index
        # @raise [MalformedError]
        sig { params(value: String, key: String, where: String).returns(String) }
        def prose(value, key, where)
          named = SIBLING_BY_INDEX.match(value)
          return value if named.nil?

          raise MalformedError,
            "#{where}'s #{key.inspect} names a sibling by its index (#{named[0].inspect}) — a sibling belongs in \"near\" or \"consumes\""
        end

        sig { params(value: T.untyped, index: Integer, count: Integer, where: String).returns(T::Array[Integer]) }
        def indices(value, index, count, where)
          return [] if value.nil?
          raise MalformedError, "#{where} must be a list of node indices" unless value.is_a?(Array)

          value.map { |item| index_of(item, index, count, where) }
        end

        sig { params(item: T.untyped, index: Integer, count: Integer, where: String).returns(Integer) }
        def index_of(item, index, count, where)
          raise MalformedError, "#{where} names #{item.inspect}, not a node index (0 to #{count - 1})" unless item.is_a?(Integer) && item.between?(0, count - 1)
          raise MalformedError, "#{where} names the node itself" if item == index

          item
        end

        sig { params(value: T.untyped, where: String).returns(T::Array[Contract]) }
        def contracts(value, where)
          raise MalformedError, "#{where} lacks a non-empty \"provides\" list" unless value.is_a?(Array) && !value.empty?

          value.map do |item|
            raise MalformedError, "#{where} has a provides entry that is not {\"name\", \"text\"}" unless item.is_a?(Hash)

            Contract.new(name: text(item, "name", "#{where} provides"), text: text(item, "text", "#{where} provides"))
          end
        end

        sig do
          params(
            value: T.untyped, index: Integer, count: Integer, where: String, default_repo: String, default_org: T.nilable(String),
          ).returns(T::Array[Consumption])
        end
        def consumptions(value, index, count, where, default_repo, default_org)
          return [] if value.nil?
          raise MalformedError, "#{where}'s \"consumes\" must be a list" unless value.is_a?(Array)

          value.map do |item|
            raise MalformedError, "#{where} has a consumes entry that is not {\"name\", \"from\"}" unless item.is_a?(Hash)

            from = item["from"]
            Consumption.new(
              name: text(item, "name", "#{where} consumes"),
              from: from.is_a?(Integer) ? index_of(from, index, count, "#{where} consumes") : ref(from, "#{where} consumes", default_repo, default_org),
            )
          end
        end

        sig { params(value: T.untyped, where: String, default_repo: String, default_org: T.nilable(String)).returns(IssueRef) }
        def ref(value, where, default_repo, default_org)
          raise MalformedError, "#{where} names #{value.inspect}, not a node index or an issue ref" unless value.is_a?(String)

          IssueRef.parse(value, default_repo: default_repo, default_org: default_org)
        rescue IssueRef::MalformedError => e
          raise MalformedError, "#{where}: #{e.message}"
        end

        # @raise [MalformedError]
        sig { params(value: T.untyped).returns(T::Array[String]) }
        def target_repos(value)
          return [] if value.nil?
          raise MalformedError, "\"target_repos\" must be a list of owner/repo" unless value.is_a?(Array)

          value.map do |item|
            raise MalformedError, "\"target_repos\" names #{item.inspect}, not owner/repo" unless item.is_a?(String) && item.match?(OWNER_REPO)

            item
          end
        end

        sig { params(value: T.untyped, default_repo: String, default_org: T.nilable(String)).returns(T::Array[Amendment]) }
        def amendments(value, default_repo, default_org)
          return [] if value.nil?
          raise MalformedError, "\"amends\" must be a list of {\"plan\", \"anchor\", \"change\"}" unless value.is_a?(Array)

          value.map do |item|
            raise MalformedError, "an amends entry is not {\"plan\", \"anchor\", \"change\"}" unless item.is_a?(Hash)

            Amendment.new(
              plan: ref(item["plan"], "amends", default_repo, default_org),
              anchor: text(item, "anchor", "amends"),
              change: text(item, "change", "amends"),
            )
          end
        end
      end
    end
  end
end

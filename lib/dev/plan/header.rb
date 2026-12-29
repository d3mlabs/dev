# typed: strict
# frozen_string_literal: true

require "json"
require "yaml"
require_relative "node_facts"

module Dev
  module Plan
    extend T::Sig

    module_function

    # Normalize a markdown plan body for the issue: LF, single trailing
    # newline. Callers pass the markdown body only — not Cursor YAML
    # frontmatter or the ai-flow sync header.
    #
    # @param plan_body [String]
    # @return [String]
    sig { params(plan_body: String).returns(String) }
    def to_issue_body(plan_body)
      "#{plan_body.rstrip}\n"
    end

    # Normalize an issue body to a local markdown plan body. Issue bodies use
    # CRLF when edited via the GitHub web UI, so normalize to LF — the local
    # file and merge base always use LF. The result is markdown only (GitHub
    # never stores Cursor frontmatter).
    #
    # @param issue_body [String, nil]
    # @return [String]
    sig { params(issue_body: T.nilable(String)).returns(String) }
    def from_issue_body(issue_body)
      "#{(issue_body || "").gsub("\r\n", "\n").rstrip}\n"
    end

    # The ai-flow sync header: an HTML comment at the top of a linked plan file
    # (invisible in both GitHub and Cursor plan rendering) carrying the issue
    # cross-reference, the remote `updated_at` recorded at last sync, and —
    # once `dev plan pull` has written it — the store's facts about the
    # issue under `store:` (plans#137). `issue:` and `synced_at:` are the
    # sync guard's; `store:` is the store's, written whole by every pull and
    # read by `LocalStore`; neither is ever sent to the issue.
    class Header
      extend T::Sig

      # The header's lines: the two the guard reads, then the optional
      # `store:` block — every line indented under it, the nested
      # `pull_request:` mapping included — up to the closing fence.
      PATTERN = /\A<!-- ai-flow\nissue: (?<owner_repo>[^#\s]+)#(?<number>\d+)\nsynced_at: (?<synced_at>\S+)\n(?<store>store:\n(?:  [^\n]*\n)*)?-->\n/
      # The key the store's facts sit under.
      STORE_KEY = "store"
      # A string YAML reads back as itself when written bare, in a mapping
      # or a flow sequence alike: letters first, then nothing a flow
      # indicator, a comment or a mapping could start. Anything else —
      # a timestamp, a title with spaces, `yes` — is written quoted.
      PLAIN_SCALAR = %r{\A[A-Za-z][A-Za-z0-9/_.:#@-]*\z}

      # @return [String] "owner/repo"
      sig { returns(String) }
      attr_reader :owner_repo

      # @return [Integer] issue number
      sig { returns(Integer) }
      attr_reader :number

      # @return [String] remote `updated_at` recorded at last sync (ISO 8601)
      sig { returns(String) }
      attr_reader :synced_at

      # @return [NodeFacts, nil] the store's facts, as the last pull wrote
      #   them; nil on a file nothing has pulled since they were added
      sig { returns(T.nilable(NodeFacts)) }
      attr_reader :store

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param synced_at [String]
      # @param store [NodeFacts, nil] the store's facts
      sig { params(owner_repo: String, number: Integer, synced_at: String, store: T.nilable(NodeFacts)).void }
      def initialize(owner_repo:, number:, synced_at:, store: nil)
        @owner_repo = owner_repo
        @number = number
        @synced_at = synced_at
        @store = store
      end

      class << self
        extend T::Sig

        # Split a plan file's content into its header and body.
        #
        # @param content [String]
        # @return [Array(Header | nil, String)] header (nil when unlinked) and body
        sig { params(content: String).returns([T.nilable(Header), String]) }
        def split(content)
          match = PATTERN.match(content)
          return [nil, content] unless match

          header = new(
            owner_repo: T.must(match[:owner_repo]),
            number: Integer(T.must(match[:number])),
            synced_at: T.must(match[:synced_at]),
            store: match[:store].nil? ? nil : parse_store(T.must(match[:store])),
          )
          [header, match.post_match]
        end

        private

        # The `store:` block as facts. A block that is not what dev wrote —
        # a hand edit, an editor's reformatting — reads as no facts rather
        # than a refusal: the guard's two lines above it must keep working
        # so `dev plan pull` can overwrite the block whole, which is the
        # one repair (plans#137, *a header edited by hand is overwritten
        # at the next refresh*); `LocalStore` names the file it cannot read.
        #
        # @param text [String] the block, `store:` line through its last indented line
        # @return [NodeFacts, nil]
        sig { params(text: String).returns(T.nilable(NodeFacts)) }
        def parse_store(text)
          mapping = YAML.safe_load(text).fetch(STORE_KEY)
          return nil unless mapping.is_a?(Hash)

          NodeFacts.from_h(mapping)
        rescue Psych::SyntaxError, Psych::DisallowedClass, NodeFacts::MalformedError
          nil
        end
      end

      # @return [String] "owner/repo#number"
      sig { returns(String) }
      def issue_ref
        "#{owner_repo}##{number}"
      end

      # @param synced_at [String] new sync timestamp
      # @return [Header] the same facts under the new sync point
      sig { params(synced_at: String).returns(Header) }
      def with_synced_at(synced_at)
        self.class.new(owner_repo: owner_repo, number: number, synced_at: synced_at, store: store)
      end

      # @param store [NodeFacts] the store's facts, as just read
      # @return [Header] the same sync point over the new facts
      sig { params(store: NodeFacts).returns(Header) }
      def with_store(store)
        self.class.new(owner_repo: owner_repo, number: number, synced_at: synced_at, store: store)
      end

      # @return [String] the serialized header block (trailing newline included)
      sig { returns(String) }
      def render
        "<!-- ai-flow\nissue: #{issue_ref}\nsynced_at: #{synced_at}\n#{store_block}-->\n"
      end

      private

      # @return [String] the `store:` block, one line per fact; "" without facts
      sig { returns(String) }
      def store_block
        facts = store
        return "" if facts.nil?

        ["#{STORE_KEY}:", *yaml_lines(facts.to_h, "  ")].join("\n") + "\n"
      end

      # A mapping as YAML lines: a nested mapping opens a key and indents
      # under it, a list is a flow sequence, everything else one scalar.
      #
      # @param mapping [Hash] strings, booleans, nils, lists of strings, nested mappings
      # @param indent [String] the spaces before each key
      # @return [Array<String>]
      sig { params(mapping: T::Hash[String, T.untyped], indent: String).returns(T::Array[String]) }
      def yaml_lines(mapping, indent)
        mapping.flat_map do |key, value|
          case value
          when Hash then ["#{indent}#{key}:", *yaml_lines(value, "#{indent}  ")]
          when Array then ["#{indent}#{key}: [#{value.map { |item| scalar(item) }.join(", ")}]"]
          else ["#{indent}#{key}: #{scalar(value)}"]
          end
        end
      end

      # @param value [String, Boolean, nil]
      # @return [String] the value as a YAML scalar that reads back as itself
      sig { params(value: T.untyped).returns(String) }
      def scalar(value)
        case value
        when nil then "null"
        when true, false then value.to_s
        else
          text = value.to_s
          plain?(text) ? text : JSON.generate(text)
        end
      end

      # @param text [String]
      # @return [Boolean] whether YAML reads the bare text back as the same
      #   string — `PLAIN_SCALAR` starts with a letter, so no date, number
      #   or symbol can hide in it; what YAML still types otherwise
      #   (`null`, `true`, `no`) fails the readback and is quoted
      sig { params(text: String).returns(T::Boolean) }
      def plain?(text)
        text.match?(PLAIN_SCALAR) && YAML.safe_load(text) == text
      end
    end
  end
end

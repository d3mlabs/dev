# typed: strict
# frozen_string_literal: true

require_relative "issue_ref"

module Dev
  module Plan
    # The header of a split's draft: an HTML comment at the top of a plan
    # file `dev plan split` rendered for one staged node (plans#137),
    # naming the node's slug in the plan's `## Subtasks` and the plan
    # being split. A draft is an unlinked plan file — no issue yet — that
    # `link` never resolves as the sole unlinked plan; `split --apply`
    # links it to the issue it creates, and this header gives way to the
    # sync header.
    class DraftHeader
      extend T::Sig

      # A node's slug, as the `## Subtasks` section names it.
      SLUG = /[a-z][a-z0-9-]*/
      PATTERN = /\A<!-- ai-flow\nslug: (?<slug>#{SLUG.source})\nplan: (?<owner_repo>[^#\s]+)#(?<number>\d+)\n-->\n/

      sig { returns(String) }
      attr_reader :slug

      # @return [IssueRef] the plan the draft is a node of
      sig { returns(IssueRef) }
      attr_reader :plan

      # @param slug [String]
      # @param plan [IssueRef]
      sig { params(slug: String, plan: IssueRef).void }
      def initialize(slug:, plan:)
        @slug = slug
        @plan = plan
      end

      class << self
        extend T::Sig

        # Split a plan file's content into its draft header and body.
        #
        # @param content [String]
        # @return [Array(DraftHeader | nil, String)] the header (nil when the file is no draft) and the body
        sig { params(content: String).returns([T.nilable(DraftHeader), String]) }
        def split(content)
          match = PATTERN.match(content)
          return [nil, content] unless match

          plan = IssueRef.new(owner_repo: T.must(match[:owner_repo]), number: Integer(T.must(match[:number])))
          [new(slug: T.must(match[:slug]), plan: plan), match.post_match]
        end
      end

      # @return [String] the serialized header block (trailing newline included)
      sig { returns(String) }
      def render
        "<!-- ai-flow\nslug: #{slug}\nplan: #{plan}\n-->\n"
      end
    end
  end
end

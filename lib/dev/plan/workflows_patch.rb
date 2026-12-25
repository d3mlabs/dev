# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Plan
    # The workflow diff a pass withheld from its commit (dev#1181): the
    # App identity a job pushes as holds no `workflows` permission, so a
    # change under `.github/workflows/**` travels as a patch in the pass's
    # comment instead, under `<!-- dev-plan:workflows-patch -->`, for
    # `dev plan apply-workflows` to push with an operator's credentials.
    # This is the patch's text both ways: the comment section a pass
    # writes, and the patch read back out of a comment — a marked one, or
    # ai-flow's `<details><summary>the patch</summary>` block until
    # ai-flow adopts the marker.
    class WorkflowsPatch
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The text has no diff in it.
      class EmptyPatchError < ArgumentError; end

      # The line the comment section opens with: what a reader looks for.
      MARKER = "<!-- dev-plan:workflows-patch -->"
      # The PR body's pointer at the comment holding the patch: what a
      # board's Enter opens.
      POINTER = /<!-- dev-plan:workflows-patch (?<url>\S+) -->/
      # The fold the diff sits under — ai-flow's own line, so a comment of
      # its writing reads by the same anchor until it adopts the marker.
      SUMMARY = "<details><summary>the patch</summary>"
      # A fenced `diff` block, however long its fence — the patch may hold
      # backticks of its own, so the fence written is longer than any run
      # inside, and the fence read is whatever opened the block.
      FENCE = /^(?<fence>`{3,})diff\n(?<diff>.*?)^\k<fence>$/m
      FILE_HEADER = %r{^diff --git a/(?<path>\S+) b/}

      # @return [String] the unified diff, `git apply --index` ready, newline-terminated
      sig { returns(String) }
      attr_reader :diff

      # @param diff [String] `git diff --cached --binary -- .github/workflows`
      # @raise [EmptyPatchError] on blank text
      sig { params(diff: String).void }
      def initialize(diff:)
        raise EmptyPatchError, "the patch is empty" if diff.strip.empty?

        @diff = T.let(diff.end_with?("\n") ? diff : "#{diff}\n", String)
      end

      class << self
        extend T::Sig

        # The patch a comment carries, if one: the fenced diff after the
        # marker, else after ai-flow's summary line.
        #
        # @param text [String] a comment's markdown
        # @return [WorkflowsPatch, nil] nil for a comment carrying neither
        sig { params(text: String).returns(T.nilable(WorkflowsPatch)) }
        def in_comment(text)
          unix = text.gsub("\r\n", "\n")
          anchor = unix.index(MARKER) || unix.index(SUMMARY)
          return nil if anchor.nil?

          match = FENCE.match(unix, anchor)
          match && new(diff: T.must(match[:diff]))
        end

        # @param comment_url [String] the comment holding the patch
        # @return [String] the PR body's pointer at it
        sig { params(comment_url: String).returns(String) }
        def pointer(comment_url)
          "<!-- dev-plan:workflows-patch #{comment_url} -->"
        end

        # @param body [String] a PR body
        # @return [String, nil] the comment the body points at, if it does
        sig { params(body: String).returns(T.nilable(String)) }
        def pointed_comment(body)
          match = POINTER.match(body)
          match && T.must(match[:url])
        end
      end

      # @return [Array<String>] the paths the patch touches, in diff order
      sig { returns(T::Array[String]) }
      def files
        @diff.scan(FILE_HEADER).flatten.map(&:to_s)
      end

      # The comment section: the marker, then the diff folded under a
      # `<details>` — the same shape ai-flow writes, so one reader serves
      # both until ai-flow adopts the marker.
      #
      # @return [String]
      sig { returns(String) }
      def section
        fence = "`" * [3, longest_backtick_run + 1].max
        "#{MARKER}\n#{SUMMARY}\n\n#{fence}diff\n#{@diff}#{fence}\n\n</details>"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@diff]
      end

      private

      # @return [Integer] the longest run of backticks inside the diff; 0 without any
      sig { returns(Integer) }
      def longest_backtick_run
        @diff.scan(/`+/).map(&:size).max || 0
      end
    end
  end
end

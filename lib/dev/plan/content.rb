# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "dev/plan/draft_header"
require "dev/plan/header"
require "dev/plan/frontmatter"
require "dev/plan/sub_issues"

module Dev
  module Plan
    # The on-disk layers of a plan file: ai-flow sync header — or, on a
    # split's draft, the draft header naming its slug and plan — optional
    # Cursor session comment, optional Cursor YAML frontmatter, the
    # markdown body, and, under it, the optional sub-issues render `dev
    # plan pull` writes. Sync compares and ships the markdown body only;
    # the headers, the session comment, the frontmatter and the render
    # stay local.
    class Content
      extend T::Sig

      # The one-line HTML comment Cursor's plan tool writes at the top of a
      # plan file to tie it to the authoring session. Local editor state, like
      # the frontmatter; never part of the issue body.
      SESSION_COMMENT_PATTERN = T.let(/\A<!-- \h{8}-\h{4}-\h{4}-\h{4}-\h{12} -->\n/, Regexp)

      # @return [Dev::Plan::Header, nil]
      sig { returns(T.nilable(Header)) }
      attr_reader :header

      # @return [Dev::Plan::DraftHeader, nil] the split's draft header; nil
      #   on a linked plan and on a plain unlinked one
      sig { returns(T.nilable(DraftHeader)) }
      attr_reader :draft

      # @return [String, nil] Cursor's session comment line, newline included
      sig { returns(T.nilable(String)) }
      attr_reader :session_comment

      # @return [String, nil] raw frontmatter block including `---` fences
      sig { returns(T.nilable(String)) }
      attr_reader :frontmatter

      # @return [String] markdown body (canonical plan prose)
      sig { returns(String) }
      attr_reader :body

      # @return [String, nil] the sub-issues render under the body (see
      #   SubIssues), as last pulled
      sig { returns(T.nilable(String)) }
      attr_reader :sub_issues

      class << self
        extend T::Sig

        # Parse a plan file into its layers. Canonical on-disk order is header,
        # then optional session comment, then optional frontmatter, then body,
        # then the optional sub-issues render. Cursor's own layouts are
        # recognized too: the session comment on line 1 of an unlinked draft,
        # and frontmatter above the ai-flow header (with a blank line after
        # the closing fence); {#render} rewrites canonical order. Stacked
        # frontmatter blocks — an empty one Cursor wrote above the real one —
        # are collapsed to the block that carries content.
        #
        # @param content [String]
        # @return [Content]
        sig { params(content: String).returns(Content) }
        def parse(content)
          front = parse_front(content)
          body, sub_issues = SubIssues.split(front.body)
          front.with_body(body).with_sub_issues(sub_issues)
        end

        private

        # The layers above the sub-issues render.
        #
        # @param content [String]
        # @return [Content] with the render, when any, still inside `body`
        sig { params(content: String).returns(Content) }
        def parse_front(content)
          session_comment, content = split_session_comment(content)
          header, remainder = Header.split(without_leading_blank_lines(content))
          if header
            session_comment, remainder = split_session_comment(remainder) if session_comment.nil?
            frontmatter, body = split_stacked_frontmatter(remainder)
            return new(header: header, session_comment: session_comment, frontmatter: frontmatter, body: body)
          end

          draft, remainder = DraftHeader.split(without_leading_blank_lines(content))
          if draft
            session_comment, remainder = split_session_comment(remainder) if session_comment.nil?
            frontmatter, body = split_stacked_frontmatter(remainder)
            return new(header: nil, draft: draft, session_comment: session_comment, frontmatter: frontmatter, body: body)
          end

          # Frontmatter may sit above a misplaced ai-flow header.
          frontmatter, after_frontmatter = split_stacked_frontmatter(content)
          if frontmatter
            header, body = Header.split(without_leading_blank_lines(after_frontmatter))
            # No header: keep the body byte-exact (the stripped copy was only
            # for detection).
            return new(
              header: header,
              session_comment: session_comment,
              frontmatter: frontmatter,
              body: header ? body : after_frontmatter,
            )
          end

          new(header: nil, session_comment: session_comment, frontmatter: nil, body: content)
        end

        # Peel Cursor's session comment when it is the very first line.
        # Anything else — including an ordinary HTML comment that opens the
        # markdown body — is left untouched, byte-exact.
        #
        # @param content [String]
        # @return [Array(String | nil, String)] the comment line (or nil) and
        #   the remainder
        sig { params(content: String).returns([T.nilable(String), String]) }
        def split_session_comment(content)
          match = SESSION_COMMENT_PATTERN.match(content)
          return [nil, content] if match.nil?

          [T.must(match[0]), match.post_match]
        end

        # Peel the leading frontmatter, collapsing stacked blocks: while the
        # peeled block is empty and another block follows (blank lines between
        # them tolerated), drop it in favor of the next one. Peeling stops at
        # the first block that carries content, so a body that merely starts
        # with something frontmatter-shaped is never consumed. A solitary empty
        # block (a fresh Cursor draft) is kept as-is.
        #
        # @param content [String]
        # @return [Array(String | nil, String)] the surviving frontmatter block
        #   (or nil) and the remainder
        sig { params(content: String).returns([T.nilable(String), String]) }
        def split_stacked_frontmatter(content)
          frontmatter, remainder = Frontmatter.split(content)
          return [nil, content] if frontmatter.nil?

          while Frontmatter.empty?(frontmatter)
            next_frontmatter, next_remainder = Frontmatter.split(without_leading_blank_lines(remainder))
            break if next_frontmatter.nil?

            frontmatter = next_frontmatter
            remainder = next_remainder
          end
          [frontmatter, remainder]
        end

        # The Header pattern is anchored at the start of its input, so blank
        # lines ahead of the comment (Cursor writes one after its frontmatter
        # fence) are skipped before detection — and only for detection.
        #
        # @param content [String]
        # @return [String]
        sig { params(content: String).returns(String) }
        def without_leading_blank_lines(content)
          content.sub(/\A(?:[ \t]*\n)+/, "")
        end
      end

      # @param header [Dev::Plan::Header, nil]
      # @param frontmatter [String, nil]
      # @param body [String]
      # @param draft [Dev::Plan::DraftHeader, nil] the split's draft header
      # @param session_comment [String, nil] Cursor's session comment line
      # @param sub_issues [String, nil] the sub-issues render
      sig do
        params(
          header: T.nilable(Header),
          frontmatter: T.nilable(String),
          body: String,
          draft: T.nilable(DraftHeader),
          session_comment: T.nilable(String),
          sub_issues: T.nilable(String),
        ).void
      end
      def initialize(header:, frontmatter:, body:, draft: nil, session_comment: nil, sub_issues: nil)
        @header = header
        @draft = draft
        @session_comment = session_comment
        @frontmatter = frontmatter
        @body = body
        @sub_issues = sub_issues
      end

      # Serialize in canonical order: ai-flow header (the draft header on
      # a draft), optional session comment, optional frontmatter, markdown
      # body, optional sub-issues render.
      #
      # @return [String]
      sig { returns(String) }
      def render
        "#{header&.render || draft&.render}#{session_comment}#{frontmatter}#{body}#{sub_issues}"
      end

      # Land the render whole at the path: written beside it under a
      # name of this process's own, then renamed into place, so a reader
      # in another process — a `LocalStore` under a driver refreshing the
      # same directory (plans#137) — finds the file as it was or as it
      # is, never its first bytes, and two writers of one file each land
      # a whole one, the later standing.
      #
      # @param path [Pathname] where the file goes; its directory made on the way
      # @return [void]
      sig { params(path: Pathname).void }
      def write(path)
        FileUtils.mkdir_p(path.dirname)
        staged = path.sub_ext("#{path.extname}.#{Process.pid}.tmp")
        staged.write(render)
        File.rename(staged, path)
      end

      # The file linked: the sync header over the same layers, the draft
      # header — a draft's, until its issue exists — given up.
      #
      # @param header [Dev::Plan::Header, nil]
      # @return [Content]
      sig { params(header: T.nilable(Header)).returns(Content) }
      def with_header(header)
        self.class.new(
          header: header, session_comment: session_comment, frontmatter: frontmatter, body: body, sub_issues: sub_issues,
        )
      end

      # @param body [String]
      # @return [Content]
      sig { params(body: String).returns(Content) }
      def with_body(body)
        self.class.new(
          header: header, draft: draft, session_comment: session_comment, frontmatter: frontmatter, body: body,
          sub_issues: sub_issues,
        )
      end

      # @param sub_issues [String, nil] the sub-issues render, nil to drop it
      # @return [Content]
      sig { params(sub_issues: T.nilable(String)).returns(Content) }
      def with_sub_issues(sub_issues)
        self.class.new(
          header: header, draft: draft, session_comment: session_comment, frontmatter: frontmatter, body: body,
          sub_issues: sub_issues,
        )
      end

      # @param synced_at [String]
      # @return [Content]
      sig { params(synced_at: String).returns(Content) }
      def with_synced_at(synced_at)
        with_header(T.must(header).with_synced_at(synced_at))
      end
    end
  end
end

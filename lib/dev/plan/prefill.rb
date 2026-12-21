# typed: strict
# frozen_string_literal: true

require_relative "templates"

module Dev
  module Plan
    # The template sections a new plan's placement already answers, written
    # into the scaffold so the author starts from facts rather than guidance:
    # a parent fills Background with the parent's anchors and Out with the
    # parent's other children; blockers fill Consumes with one placeholder
    # each. A section the placement says nothing about keeps its guidance,
    # and a template without the heading is left as it is.
    module Prefill
      extend T::Sig

      # The parent as the prefill reads it: its ref, title and page.
      Parent = Struct.new(:ref, :title, :html_url, keyword_init: true)

      # The placeholder a Consumes entry opens with — the author replaces it
      # with the name of the Provides entry this plan takes from the blocker.
      CONSUMES_NAME_PLACEHOLDER = "`<name>`"

      module_function

      # @param body [String] the template body
      # @param parent [Parent, nil] the plan this one is a sub-issue of
      # @param siblings [Array<Dev::Plan::SubIssues::Entry>] the parent's other children
      # @param blockers [Array<Dev::Plan::IssueRef>] the issues this plan waits on
      # @return [String] the body with the answered sections filled
      sig do
        params(
          body: String,
          parent: T.nilable(Parent),
          siblings: T::Array[SubIssues::Entry],
          blockers: T::Array[IssueRef],
        ).returns(String)
      end
      def apply(body, parent:, siblings:, blockers:)
        filled = body
        filled = replace_section(filled, Templates::BACKGROUND_HEADING, background(parent)) if parent
        filled = replace_section(filled, Templates::SCOPE_OUT_HEADING, out(siblings)) unless siblings.empty?
        filled = replace_section(filled, Templates::SCOPE_CONSUMES_HEADING, consumes(blockers)) unless blockers.empty?
        filled
      end

      # @param parent [Parent]
      # @return [String] the parent's anchors as this plan's background
      sig { params(parent: Parent).returns(String) }
      def background(parent)
        "Part of [#{parent.ref}](#{parent.html_url}), *#{parent.title}*. " \
          "Its [TL;DR](#{parent.html_url}#tldr) and [Key decisions](#{parent.html_url}#key-decisions) " \
          "are this plan's background: link the anchors it relies on, never copy them."
      end

      # @param siblings [Array<Dev::Plan::SubIssues::Entry>]
      # @return [String] one line per sibling, by ref and title
      sig { params(siblings: T::Array[SubIssues::Entry]).returns(String) }
      def out(siblings)
        siblings.map { |sibling| "- #{sibling.ref} — #{sibling.title}" }.join("\n")
      end

      # @param blockers [Array<Dev::Plan::IssueRef>]
      # @return [String] one placeholder entry per blocker, in the template's `name — ref` shape
      sig { params(blockers: T::Array[IssueRef]).returns(String) }
      def consumes(blockers)
        blockers.map { |blocker| "- #{CONSUMES_NAME_PLACEHOLDER} — #{blocker}" }.join("\n")
      end

      # Replace what sits under a heading — up to the next heading of any
      # level, or the end — with `text`. A body without the heading is
      # returned unchanged: a repo-owned template may not carry it.
      #
      # @param body [String]
      # @param heading [String] the heading line, exactly
      # @param text [String] the section's new content
      # @return [String]
      sig { params(body: String, heading: String, text: String).returns(String) }
      def replace_section(body, heading, text)
        section = /^#{Regexp.escape(heading)}\n.*?(?=^#|\z)/m
        return body unless body.match?(section)

        body.sub(section, "#{heading}\n\n#{text}\n\n")
      end
    end
  end
end

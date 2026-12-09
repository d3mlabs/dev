# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # The plan's native sub-issues, rendered into the local plan file by
    # `dev plan pull` as a read-only layer under the markdown body.
    #
    # After ai-flow's `/split --apply`, a plan's decomposition is three
    # GitHub facts — the sub-issue relationship, the blocked-by edge, the
    # assignee of a human-held step — and nothing in the issue body. The
    # render shows them where the plan is read locally; it is computed on
    # every pull and never pushed (Content keeps it out of the body that
    # syncs), so it cannot drift from GitHub between two pulls and a
    # sub-issue added, closed or assigned by hand shows on the next one.
    module SubIssues
      extend T::Sig

      # The line that opens the render. Everything from it to the end of the
      # file is the render; a body never contains it.
      MARKER = "<!-- ai-flow:sub-issues — rendered by `dev plan pull`, read-only; `dev plan push` never sends it -->"

      # One sub-issue as the render needs it: `ref` is "owner/repo#n",
      # `blocked_by` the refs of the issues still gating it.
      Entry = Struct.new(:ref, :title, :state, :assignees, :blocked_by, keyword_init: true)

      class << self
        extend T::Sig

        # @param entries [Array<Entry>] the plan's sub-issues, GitHub's order
        # @return [String, nil] the render (leading blank line, marker,
        #   heading, one line per sub-issue), nil when there are none
        sig { params(entries: T::Array[Entry]).returns(T.nilable(String)) }
        def render(entries)
          return nil if entries.empty?

          open_count = entries.count { |entry| entry.state == "open" }
          lines = entries.map { |entry| line(entry) }
          "\n#{MARKER}\n## Sub-issues (#{open_count} open, #{entries.size - open_count} closed)\n\n#{lines.join("\n")}\n"
        end

        # Separate a plan body from the render that may follow it.
        #
        # @param content [String] the body layer as read from disk
        # @return [Array(String, String | nil)] the body alone, byte-exact,
        #   and the render (nil when there is none)
        sig { params(content: String).returns([String, T.nilable(String)]) }
        def split(content)
          index = content.index("\n#{MARKER}\n")
          return [content, nil] if index.nil?

          [T.must(content[0...index]), T.must(content[index..])]
        end

        private

        # @return [String] "- [ ] owner/repo#n Title — @a, @b — blocked by owner/repo#m"
        sig { params(entry: Entry).returns(String) }
        def line(entry)
          box = entry.state == "open" ? "[ ]" : "[x]"
          suffixes = []
          suffixes << entry.assignees.map { |login| "@#{login}" }.join(", ") unless entry.assignees.empty?
          suffixes << "blocked by #{entry.blocked_by.join(", ")}" unless entry.blocked_by.empty?
          ["- #{box} #{entry.ref} #{entry.title}", *suffixes].join(" — ")
        end
      end
    end
  end
end

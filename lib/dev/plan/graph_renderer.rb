# typed: strict
# frozen_string_literal: true

require_relative "check"
require_relative "issue_ref"
require_relative "snapshot"
require_relative "state_column"

module Dev
  module Plan
    # The terminal view of a snapshot — the one renderer dev ships, since
    # the CLI is the surface dev owns (plans#104, *dev emits the model*).
    # One line per node in topological order: the state's glyph and word,
    # ref, title, then what explains the state, the PR or run link, and
    # for a node outside the ref's subtree the plan it belongs to; the
    # ready set called out; then each check finding. Refs are spelled as a
    # plan of the scope's owner writes them (`plans#105`, `dev#1072`).
    class GraphRenderer
      extend T::Sig

      # What a line says when the snapshot has no node to show.
      EMPTY = "no nodes"

      # @param state_column [StateColumn] the state column every node line opens with
      sig { params(state_column: StateColumn).void }
      def initialize(state_column: StateColumn.new)
        @state_column = state_column
      end

      # @param snapshot [Snapshot]
      # @return [Array<String>] the lines, Ui markup included
      sig { params(snapshot: Snapshot).returns(T::Array[String]) }
      def lines(snapshot)
        from = owner_repo_of(snapshot)
        ref_width = snapshot.rows.map { |row| row.node.ref.relative_to(from).size }.max || 0
        node_lines = snapshot.rows.map { |row| node_line(row, from, ref_width) }
        node_lines = [EMPTY] if node_lines.empty?
        [*node_lines, ready_line(snapshot, from), *snapshot.checks.map { |check| check_line(check, from) }]
      end

      private

      sig { params(row: Snapshot::Row, from: String, ref_width: Integer).returns(String) }
      def node_line(row, from, ref_width)
        node = row.node
        line = +"#{@state_column.cell(row.state)} #{node.ref.relative_to(from).ljust(ref_width)}  #{node.title}"
        line << " (#{T.must(node.parent).relative_to(from)})" if row.external && node.parent
        line << " — sub-plan of #{node.sub_issue_count}" if node.sub_plan?
        reason = row.derived.reason(from: from)
        line << " — #{reason}" if reason
        link = node.pull_request&.url || row.run&.url
        line << " — #{link}" if link
        line
      end

      sig { params(snapshot: Snapshot, from: String).returns(String) }
      def ready_line(snapshot, from)
        ready = snapshot.ready
        return "ready: nothing" if ready.empty?

        "ready: #{ready.map { |row| row.node.ref.relative_to(from) }.join(", ")}"
      end

      sig { params(check: Check, from: String).returns(String) }
      def check_line(check, from)
        glyph = check.failure? ? "{{x}}" : "{{i}}"
        ref = check.ref
        subject = ref ? "#{ref.relative_to(from)} " : ""
        "#{glyph} #{check.level.serialize}: #{subject}#{check.message}"
      end

      # @return [String] the repo refs are shortened against: the root's,
      #   or the org plans repo
      sig { params(snapshot: Snapshot).returns(String) }
      def owner_repo_of(snapshot)
        snapshot.reach.root&.owner_repo || snapshot.reach.scope
      end
    end
  end
end

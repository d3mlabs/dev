# typed: strict
# frozen_string_literal: true

require_relative "check"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "snapshot"
require_relative "state_column"
require_relative "terminal_row"

module Dev
  module Plan
    # The terminal view of a snapshot — the one renderer dev ships, since
    # the CLI is the surface dev owns (plans#104, *dev emits the model*).
    # One row per node in topological order: the state's glyph and word,
    # the node's driver in a column beside it — the login, `—` for none
    # (plans#139, *the driver is a column, not a state*; dev#1295) — ref,
    # title, then what explains the state, the PR or run link, and for a
    # node outside the ref's subtree the plan it belongs to; the ready
    # set called out; then each check finding. Refs are spelled as a
    # plan of the scope's owner
    # writes them (`plans#105`, `dev#1072`). A row wider than the
    # terminal wraps under its title column (`TerminalRow`, dev#1152),
    # so the glyph and the ref appear once.
    class GraphRenderer
      extend T::Sig

      # What a line says when the snapshot has no node to show.
      EMPTY = "no nodes"
      # What the ready row opens with; its continuations hang under the refs.
      READY_PREFIX = "ready: "
      # Where a check row's continuations hang: under the word after its glyph.
      CHECK_INDENT = 2

      # @param state_column [StateColumn] the state column every node row opens with
      sig { params(state_column: StateColumn).void }
      def initialize(state_column: StateColumn.new)
        @state_column = state_column
      end

      # @param snapshot [Snapshot]
      # @param width [Integer, nil] the cells a line has (`Ui#width`); nil leaves every row one line
      # @return [Array<String>] the lines, Ui markup included
      sig { params(snapshot: Snapshot, width: T.nilable(Integer)).returns(T::Array[String]) }
      def lines(snapshot, width: nil)
        rows(snapshot).flat_map { |row| row.lines(width) }
      end

      # @param snapshot [Snapshot]
      # @return [Array<TerminalRow>] one row per node, the ready row, one per check
      sig { params(snapshot: Snapshot).returns(T::Array[TerminalRow]) }
      def rows(snapshot)
        from = owner_repo_of(snapshot)
        driver_width = snapshot.rows.map { |row| DriverIdentity.cell(row.driver).size }.max || 0
        ref_width = snapshot.rows.map { |row| row.node.ref.relative_to(from).size }.max || 0
        node_rows = snapshot.rows.map { |row| node_row(row, from, driver_width, ref_width) }
        node_rows = [TerminalRow.new(text: EMPTY, indent: 0)] if node_rows.empty?
        [*node_rows, ready_row(snapshot, from), *snapshot.checks.map { |check| check_row(check, from) }]
      end

      private

      # The driver column beside the state (plans#139, *the driver is a
      # column, not a state*; dev#1295): every row says whose the node is
      # — a login, `—` for nobody — so a reader sees which relay each
      # node waits on without asking GitHub.
      #
      # @param row [Snapshot::Row]
      # @param from [String] "owner/repo" refs are shortened against
      # @param driver_width [Integer] the driver column's width, in characters
      # @param ref_width [Integer] the ref column's width, in characters
      # @return [TerminalRow]
      sig { params(row: Snapshot::Row, from: String, driver_width: Integer, ref_width: Integer).returns(TerminalRow) }
      def node_row(row, from, driver_width, ref_width)
        node = row.node
        driver_column = DriverIdentity.cell(row.driver).ljust(driver_width)
        ref_column = node.ref.relative_to(from).ljust(ref_width)
        line = +"#{@state_column.cell(row.state)} #{driver_column}  #{ref_column}  #{node.title}"
        line << " (#{T.must(node.parent).relative_to(from)})" if row.external && node.parent
        line << " — sub-plan of #{node.sub_issue_count}" if node.plan?
        link = node.pull_request&.url || row.run&.url
        line << " — #{link}" if link
        # The title column: the state column, a space, the driver column,
        # two spaces, the ref column, two spaces. The reason is a subline there.
        indent = @state_column.width + 1 + driver_width + 2 + ref_width + 2
        TerminalRow.new(text: line, indent: indent, sublines: [row.derived.reason(from: from)].compact)
      end

      sig { params(snapshot: Snapshot, from: String).returns(TerminalRow) }
      def ready_row(snapshot, from)
        ready = snapshot.ready
        refs = ready.empty? ? "nothing" : ready.map { |row| row.node.ref.relative_to(from) }.join(", ")
        TerminalRow.new(text: "#{READY_PREFIX}#{refs}", indent: READY_PREFIX.size)
      end

      sig { params(check: Check, from: String).returns(TerminalRow) }
      def check_row(check, from)
        glyph = check.failure? ? "{{x}}" : "{{i}}"
        ref = check.ref
        subject = ref ? "#{ref.relative_to(from)} " : ""
        TerminalRow.new(text: "#{glyph} #{check.level.serialize}: #{subject}#{check.message}", indent: CHECK_INDENT)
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

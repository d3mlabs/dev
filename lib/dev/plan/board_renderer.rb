# typed: strict
# frozen_string_literal: true

require_relative "board"
require_relative "board_state"
require_relative "build_event"
require_relative "build_record"
require_relative "display_width"
require_relative "issue_ref"
require_relative "state_column"
require_relative "terminal_row"

module Dev
  module Plan
    # The board as lines (dev#1155): a pure function of the rows, the
    # board's folds, focus and scroll, the facts the session hands it
    # (where the driver is, whether it is paused, a notice for the
    # footer) and the screen's width and height — one line per cell
    # row, the first the title, the last the keys, the one above it the
    # footer (the tally, where the driver is — with what its last pass
    # cost against the hour and the tick it is paced to, plans#136 — or
    # the notice the last key
    # left), the rows between in `graph`'s columns: the state cell, the
    # ref, the title, a sub-plan's `N of M`, the reason, the link — each
    # row cut to the width, never wrapped, since a wrapped row would
    # push the ones below off the screen. A node's findings are sublines
    # under its row (dev#1226; plans#133, *findings are rows, not a
    # pane*), the plan's own and the graph's under the title. The keys
    # line names the keys that apply to the focused row and the driver's
    # state. The log view is the same shape over a pass's output: the
    # last lines that fit. The details view is one node whole: its
    # state, PR, last run and findings, each line wrapped, not cut.
    class BoardRenderer
      extend T::Sig

      FOCUSED = "❯ "
      UNFOCUSED = "  "
      EXPANDED = "▾ "
      COLLAPSED = "▸ "
      LEAF = "  "
      # What each level of the tree is set in by.
      INDENT = "  "
      # The keys line's parts: what every row answers, and what the
      # focused row and the driver's state add (dev#1226).
      KEY_SEPARATOR = " · "
      MOVE_KEYS = "↑↓ move"
      ENTER_DETAILS = "⏎ details"
      ENTER_FOLD = "⏎ fold"
      ENTER_OPEN = "⏎ open"
      FOLD_KEYS = "← → fold"
      HOLD_KEY = "h hold"
      RESUME_KEY = "r resume"
      PAUSE_KEY = "p pause"
      BUILD_KEY = "b build"
      OPEN_KEY = "o open link"
      QUIT_KEY = "q detach"
      BACK_KEY = "esc back"
      LOG_KEY = "l log"
      ISSUE_KEY = "o open issue"
      PULL_REQUEST_KEY = "O open PR"
      LOG_KEYS = T.let([BACK_KEY, QUIT_KEY].join(KEY_SEPARATOR).freeze, String)
      # The lines of a screen that are not rows: the title, the footer, the keys.
      CHROME = 3
      # What the footer says before the driver's tally: the driver's
      # execution state (dev#1225) — driving, or paused until the flag
      # lifts (`b` on the board, dev#1226).
      DRIVING = BuildEvent::Paused::DRIVING_WORD
      PAUSED = T.let("#{BuildEvent::Paused::PAUSED_WORD} — nothing dispatched until b".freeze, String)
      # What the footer says of a driving driver at a lull (dev#1232):
      # nothing in flight, nothing ready, and what stands in the way,
      # counted by state from the rows.
      LULL = T.let("#{DRIVING} — nothing ready: ".freeze, String)
      # Each lull state's word after its count; a PR awaiting merge is
      # named by the PR, not the node's state.
      LULL_WORDS = T.let(
        {
          State::Built => ->(count) { count == 1 ? "PR to merge" : "PRs to merge" },
          State::Failed => ->(_count) { "failed" },
          State::Held => ->(_count) { "held" },
          State::Manual => ->(_count) { "manual" },
          State::Placeholder => ->(count) { count == 1 ? "placeholder" : "placeholders" },
          State::Blocked => ->(_count) { "blocked" },
        }.freeze,
        T::Hash[State, T.proc.params(count: Integer).returns(String)],
      )
      ABANDONED = "abandoned — the driver died without a tally"
      # What separates the driver's state, the budget line and the paced word in the footer.
      FOOTER_SEPARATOR = " · "
      # Where a pass's log is shown before the pass wrote anything.
      NO_LOG = "(no output yet)"
      # What a details line says of a fact the node has none of.
      NONE = "none"
      # What `worktree:` says of a completed pass whose record names none: the
      # pass removes its worktree with a PR or a closure, and keeps it on a
      # failure (dev#1234).
      REMOVED_WORKTREE = T.let("#{NONE} — removed by the pass".freeze, String)
      # The details view's label column: each fact's name, padded to it.
      DETAILS_LABEL_WIDTH = 11

      # @param state_column [StateColumn] the state cell, `graph`'s
      sig { params(state_column: StateColumn).void }
      def initialize(state_column: StateColumn.new)
        @state_column = state_column
      end

      # @param height [Integer] the screen's rows
      # @return [Integer] the rows left for entries and the title's findings
      sig { params(height: Integer).returns(Integer) }
      def rows_height(height)
        [height - CHROME, 1].max
      end

      # @param state [BoardState]
      # @param height [Integer] the screen's rows
      # @return [Integer] the rows left for entries, under the title's findings
      sig { params(state: BoardState, height: Integer).returns(Integer) }
      def page_height(state, height)
        [rows_height(height) - state.unplaced_findings.size, 1].max
      end

      # @param state [BoardState]
      # @param entry [Board::Entry]
      # @return [Integer] the screen rows the entry takes: its line, its reason's under it, one per finding
      sig { params(state: BoardState, entry: Board::Entry).returns(Integer) }
      def entry_height(state, entry)
        return 1 if entry.pull_request?

        1 + (entry.row.reason ? 1 : 0) + state.findings_of(entry.row.ref).size
      end

      # The board.
      #
      # @param state [BoardState]
      # @param board [Board] folds, focus, scroll — the scroll as given, the caller having settled it
      # @param from [String] "owner/repo" refs are shortened against
      # @param title [String] the first line; the findings' count is appended when any stand
      # @param status [BuildRecord::Status] where the driver is, for the footer
      # @param paused [Boolean] whether the driver is paused — as the stream said, or as a key just set it
      # @param width [Integer] the screen's columns
      # @param height [Integer] the screen's rows
      # @param notice [String, nil] what the last key left for the footer, in place of the driver's state
      # @return [Array<String>] exactly `height` lines, each at most `width` cells
      sig do
        params(
          state: BoardState, board: Board, from: String, title: String, status: BuildRecord::Status, paused: T::Boolean,
          width: Integer, height: Integer, notice: T.nilable(String),
        ).returns(T::Array[String])
      end
      def lines(state, board, from:, title:, status:, paused:, width:, height:, notice: nil)
        shown = board.entries(state)
        ref_width = shown.map { |entry| entry.ref.relative_to(from).size }.max || 0
        current = board.current(state)
        page = shown.drop(board.scroll).take(page_height(state, height))
        rows = page.flat_map do |entry|
          next pull_request_lines(entry, from, ref_width, focused: entry.ref == current&.ref) if entry.pull_request?

          expanded = board.expanded.include?(entry.row.ref) && !state.children(entry.row.ref).empty?
          entry_lines(state, entry, from, ref_width, focused: entry.ref == current&.ref, expanded: expanded)
        end
        frame(
          titled(state, title), unplaced_finding_lines(state, from) + rows, notice || footer(state, status, from, paused),
          board_keys(current, status, paused), width: width, height: height,
        )
      end

      # A pass's log: its last lines that fit, following as it grows.
      #
      # @param title [String] the first line
      # @param text [String] the log so far
      # @param width [Integer]
      # @param height [Integer]
      # @return [Array<String>] exactly `height` lines
      sig { params(title: String, text: String, width: Integer, height: Integer).returns(T::Array[String]) }
      def log_lines(title:, text:, width:, height:)
        shown = text.empty? ? [NO_LOG] : text.lines(chomp: true).map { |line| line.split("\r").last || "" }
        frame(title, shown.last(rows_height(height)), "", LOG_KEYS, width: width, height: height)
      end

      # A node's details (dev#1226): its state and reason, its plan, its
      # PR with its standing, checks and mergeability, its last run as
      # the run record holds it — outcome, when, exit status, log and
      # worktree — or its page on the forge, and its findings in full.
      # Each line wraps under its label; the first that fit are shown.
      #
      # @param state [BoardState]
      # @param row [BoardState::Row] the node
      # @param run [BuildRecord::RunRecord, nil] the pass's record on this machine, when one was written
      # @param from [String] "owner/repo" refs are shortened against
      # @param width [Integer]
      # @param height [Integer]
      # @param notice [String, nil] what the last key left for the footer
      # @return [Array<String>] exactly `height` lines
      sig do
        params(
          state: BoardState, row: BoardState::Row, run: T.nilable(BuildRecord::RunRecord), from: String, width: Integer, height: Integer,
          notice: T.nilable(String),
        ).returns(T::Array[String])
      end
      def details_lines(state, row, run:, from:, width:, height:, notice: nil)
        facts = [
          ["state", [@state_column.cell(row.state).rstrip, row.reason].compact.join(" — ")],
          ["plan", row.plan.relative_to(from)],
          *pull_request_facts(row, from),
          *run_facts(row, run),
        ]
        body = facts.flat_map { |label, text| wrapped(labelled(label) + text, width) }
        body += finding_lines(state.findings_of(row.ref), width)
        frame("#{row.ref.relative_to(from)}  #{row.title}", body, notice || "", details_keys(row), width: width, height: height)
      end

      private

      # The lines of a screen: title, rows padded to the rows' height, footer, keys — each cut to width.
      #
      # @param title [String]
      # @param rows [Array<String>]
      # @param footer [String]
      # @param keys [String]
      # @param width [Integer]
      # @param height [Integer]
      # @return [Array<String>]
      sig { params(title: String, rows: T::Array[String], footer: String, keys: String, width: Integer, height: Integer).returns(T::Array[String]) }
      def frame(title, rows, footer, keys, width:, height:)
        body = rows.take(rows_height(height))
        body += [""] * (rows_height(height) - body.size)
        [title, *body, footer, keys].take([height, 1].max).map { |line| DisplayWidth.fit(line, width) }
      end

      # @param label [String] a details fact's name; blank for a line that continues the fact above
      # @return [String] the label column: `name:` padded to its width, or the width blank
      sig { params(label: String).returns(String) }
      def labelled(label)
        (label.empty? ? "" : "#{label}:").ljust(DETAILS_LABEL_WIDTH)
      end

      # @param state [BoardState]
      # @param title [String] the caller's first line
      # @return [String] the title, ending `· N findings (M failures)` when any stand
      sig { params(state: BoardState, title: String).returns(String) }
      def titled(state, title)
        findings = state.findings
        return title if findings.empty?

        "#{title} · #{count(findings.size, "finding")} (#{count(state.failures, "failure")})"
      end

      # @param number [Integer]
      # @param word [String] the singular
      # @return [String] `1 finding`, `2 findings`
      sig { params(number: Integer, word: String).returns(String) }
      def count(number, word)
        "#{number} #{word}#{number == 1 ? "" : "s"}"
      end

      # The findings no row carries, under the title: the plan's own and
      # the graph's, each naming its ref when it has one.
      #
      # @param state [BoardState]
      # @param from [String]
      # @return [Array<String>]
      sig { params(state: BoardState, from: String).returns(T::Array[String]) }
      def unplaced_finding_lines(state, from)
        state.unplaced_findings.map do |finding|
          "#{UNFOCUSED}#{[finding.glyph, finding.ref&.relative_to(from), finding.message].compact.join(" ")}"
        end
      end

      # One entry's lines: the focus mark, the tree indent, the fold mark,
      # then `graph`'s columns; the reason, when there is one, a subline
      # at the title column behind ↳, as `graph` sets it; then one subline
      # per finding about the node, `✗` or `i` at the title column.
      #
      # @param state [BoardState]
      # @param entry [Board::Entry]
      # @param from [String]
      # @param ref_width [Integer] the ref column's width, over the rows shown
      # @param focused [Boolean] whether it is the focused row
      # @param expanded [Boolean] whether its children are shown under it
      # @return [Array<String>] as many as `entry_height`
      sig do
        params(state: BoardState, entry: Board::Entry, from: String, ref_width: Integer, focused: T::Boolean, expanded: T::Boolean)
          .returns(T::Array[String])
      end
      def entry_lines(state, entry, from, ref_width, focused:, expanded:)
        row = entry.row
        lead = "#{focused ? FOCUSED : UNFOCUSED}#{INDENT * entry.depth}#{fold_mark(row, expanded:)}"
        text = +"#{lead}#{@state_column.cell(row.state)} #{row.ref.relative_to(from).ljust(ref_width)}  #{row.title}"
        text << " (#{row.plan.relative_to(from)})" if row.external && state.row(row.plan).nil?
        text << " — #{progress(state, row)}" if row.sub_plan
        link = row.pull_request ? row.run : (row.pr || row.run)
        text << " — #{link}" if link
        title_column = " " * (lead.size + @state_column.width + 1 + ref_width + 2)
        reason = row.reason
        sublines = reason ? ["#{title_column}#{TerminalRow::SUBLINE_MARK}#{reason}"] : []
        [text, *sublines, *state.findings_of(row.ref).map { |finding| "#{title_column}#{finding.glyph} #{finding.message}" }]
      end

      # The PR row under a built node (dev#1180): one level in from the
      # node, the PR's standing in the state column — 🧩 a workflow patch
      # awaiting an operator's push (dev#1181), ⏳ while checks run or
      # GitHub has yet to say whether it merges, ❌ conflicting or a check
      # failed, ✋ mergeable and green — then the PR's ref and caption:
      # title, the patch's notice when one waits, page. The line carries
      # the PR's page in the node's stead.
      #
      # @param entry [Board::Entry] a PR row
      # @param from [String]
      # @param ref_width [Integer] the ref column's width, over the rows shown
      # @param focused [Boolean] whether it is the focused row
      # @return [Array<String>] one line
      sig { params(entry: Board::Entry, from: String, ref_width: Integer, focused: T::Boolean).returns(T::Array[String]) }
      def pull_request_lines(entry, from, ref_width, focused:)
        pull_request = T.must(entry.pull_request)
        lead = "#{focused ? FOCUSED : UNFOCUSED}#{INDENT * entry.depth}#{LEAF}"
        cell = @state_column.standing_cell(pull_request.standing)
        ["#{lead}#{cell} #{pull_request.ref.relative_to(from).ljust(ref_width)}  #{pull_request.caption}"]
      end

      # @param row [BoardState::Row]
      # @param expanded [Boolean]
      # @return [String] ▾ for an expanded sub-plan, ▸ for a collapsed one, blank for a leaf
      sig { params(row: BoardState::Row, expanded: T::Boolean).returns(String) }
      def fold_mark(row, expanded:)
        return LEAF unless row.sub_plan

        expanded ? EXPANDED : COLLAPSED
      end

      # @param state [BoardState]
      # @param row [BoardState::Row] a sub-plan's
      # @return [String] `N of M`
      sig { params(state: BoardState, row: BoardState::Row).returns(String) }
      def progress(state, row)
        done, total = state.progress(row.ref)
        "#{done} of #{total}"
      end

      # @param state [BoardState]
      # @param status [BuildRecord::Status]
      # @param from [String]
      # @param paused [Boolean]
      # @return [String] the tally once written; `abandoned` for a driver
      #   that died without one; else where the driver is, with what its
      #   last pass cost against the hour once a pass has said, and the
      #   tick it is paced to while it is
      sig { params(state: BoardState, status: BuildRecord::Status, from: String, paused: T::Boolean).returns(String) }
      def footer(state, status, from, paused)
        tally = state.tally
        return tally_line(tally, from) if tally
        return ABANDONED if status == BuildRecord::Status::Abandoned

        budget = state.budget
        paced = state.paced
        [
          posture(state, paused),
          budget && BuildEvent::Budget.from_h(budget).caption,
          paced && BuildEvent::Paced.from_h(paced).caption,
        ].compact.join(FOOTER_SEPARATOR)
      end

      # @param state [BoardState]
      # @param paused [Boolean]
      # @return [String] where a live driver is — holding for GitHub's
      #   reset, paused, driving, or driving at a lull
      sig { params(state: BoardState, paused: T::Boolean).returns(String) }
      def posture(state, paused)
        waiting = state.waiting
        return "waiting until #{waiting.fetch("until")} — #{waiting.fetch("reason")}" if waiting
        return PAUSED if paused
        return DRIVING unless state.lull?

        lull = state.lull
        return DRIVING if lull.empty?

        LULL + lull.map { |lull_state, count| "#{count} #{LULL_WORDS.fetch(lull_state).call(count)}" }.join(", ")
      end

      # The board's keys line: what every row answers — move, Enter (the
      # details of a leaf, the fold of a sub-plan, the page of a PR row),
      # the folds, the link, detach — with the acts that apply: `h` on a
      # node row that is not held, `r` on a held or failed one, `p` while
      # a running driver drives and `b` while it is paused (dev#1226).
      #
      # @param entry [Board::Entry, nil] the focused row
      # @param status [BuildRecord::Status]
      # @param paused [Boolean]
      # @return [String]
      sig { params(entry: T.nilable(Board::Entry), status: BuildRecord::Status, paused: T::Boolean).returns(String) }
      def board_keys(entry, status, paused)
        [MOVE_KEYS, enter_key(entry), FOLD_KEYS, mark_key(entry), drive_key(status, paused), OPEN_KEY, QUIT_KEY].compact.join(KEY_SEPARATOR)
      end

      # @param entry [Board::Entry, nil] the focused row
      # @return [String] what Enter does on it
      sig { params(entry: T.nilable(Board::Entry)).returns(String) }
      def enter_key(entry)
        return ENTER_OPEN if entry&.pull_request?
        return ENTER_FOLD if entry&.row&.sub_plan

        ENTER_DETAILS
      end

      # @param entry [Board::Entry, nil] the focused row
      # @return [String, nil] `h` on a node row that is not held, `r` on a held or failed one; nothing on a PR row
      sig { params(entry: T.nilable(Board::Entry)).returns(T.nilable(String)) }
      def mark_key(entry)
        return nil if entry.nil? || entry.pull_request?

        [State::Held, State::Failed].include?(entry.row.state) ? RESUME_KEY : HOLD_KEY
      end

      # @param status [BuildRecord::Status]
      # @param paused [Boolean]
      # @return [String, nil] `p` while a running driver drives, `b` while it is paused; nothing once it ended
      sig { params(status: BuildRecord::Status, paused: T::Boolean).returns(T.nilable(String)) }
      def drive_key(status, paused)
        return nil unless status == BuildRecord::Status::Running

        paused ? BUILD_KEY : PAUSE_KEY
      end

      # @param row [BoardState::Row] the node whose details are shown
      # @return [String] the details view's keys: the log, the issue, the PR when it has one, back, detach
      sig { params(row: BoardState::Row).returns(String) }
      def details_keys(row)
        [LOG_KEY, ISSUE_KEY, (PULL_REQUEST_KEY if row.pr), BACK_KEY, QUIT_KEY].compact.join(KEY_SEPARATOR)
      end

      # @param row [BoardState::Row]
      # @param from [String]
      # @return [Array<Array(String, String)>] the PR's facts: its row as the board draws it, then
      #   mergeability, checks and the patch; its page alone for a merged one; none without
      sig { params(row: BoardState::Row, from: String).returns(T::Array[[String, String]]) }
      def pull_request_facts(row, from)
        pull_request = row.pull_request
        return [["pr", row.pr || NONE]] if pull_request.nil?

        [
          ["pr", "#{@state_column.standing_cell(pull_request.standing).rstrip}  #{pull_request.ref.relative_to(from)}  #{pull_request.caption}"],
          ["", "mergeable: #{pull_request.mergeable.serialize} · checks: #{pull_request.checks.serialize} · " \
            "workflows patch: #{pull_request.workflows_patch? ? "awaiting an operator push" : "no"}"],
        ]
      end

      # @param row [BoardState::Row]
      # @param run [BuildRecord::RunRecord, nil]
      # @return [Array<Array(String, String)>] the last run's facts from its record — how it stands and ended,
      #   when, its log and worktree — the one the pass works in while it runs, the kept one after,
      #   `none — removed by the pass` when a completed pass left none; the run's page when it is the
      #   forge's; none without
      sig { params(row: BoardState::Row, run: T.nilable(BuildRecord::RunRecord)).returns(T::Array[[String, String]]) }
      def run_facts(row, run)
        return [["run", row.run || NONE]] if run.nil?

        ended = run.ended_at
        [
          ["run", [run.status.serialize, run.outcome&.serialize, run.exit_status&.then { |code| "exit #{code}" }, run.run.url].compact.join(" · ")],
          ["", "dispatched #{run.dispatched_at.strftime(BuildRecord::TIME_FORMAT)}#{ended ? " · ended #{ended.strftime(BuildRecord::TIME_FORMAT)}" : ""}"],
          ["log", run.log&.to_s || NONE],
          ["worktree", run.worktree&.to_s || (run.status == Run::Status::Completed ? REMOVED_WORKTREE : NONE)],
        ]
      end

      # @param findings [Array<BoardState::Finding>] the node's
      # @param width [Integer]
      # @return [Array<String>] the count, then each finding whole, wrapped
      sig { params(findings: T::Array[BoardState::Finding], width: Integer).returns(T::Array[String]) }
      def finding_lines(findings, width)
        summary = findings.empty? ? NONE : "#{count(findings.size, "finding")} (#{count(findings.count(&:failure?), "failure")})"
        [labelled("findings") + summary] +
          findings.flat_map { |finding| wrapped("#{UNFOCUSED}#{finding.glyph} #{finding.message}", width, indent: UNFOCUSED.size + 2) }
      end

      # @param text [String] a details line
      # @param width [Integer]
      # @param indent [Integer] the column a continuation starts at
      # @return [Array<String>] the line wrapped between words to the width
      sig { params(text: String, width: Integer, indent: Integer).returns(T::Array[String]) }
      def wrapped(text, width, indent: DETAILS_LABEL_WIDTH)
        TerminalRow.new(text: text, indent: indent).lines(width)
      end

      # The tally as the log prints it, the kept worktrees aside; the
      # error it ended on, when one, closes it.
      #
      # @param tally [Hash] the tally event
      # @param from [String]
      # @return [String]
      sig { params(tally: T::Hash[String, T.untyped], from: String).returns(String) }
      def tally_line(tally, from)
        parts = BuildEvent::Tally::REF_KEYS.filter_map do |key|
          refs = T.cast(tally.fetch(key, []), T::Array[String])
          "#{key.tr("_", " ")}: #{refs.map { |ref| IssueRef.parse(ref, default_repo: "").relative_to(from) }.join(", ")}" unless refs.empty?
        end
        error = tally[BuildEvent::Tally::ERROR_KEY]
        ended = error ? " — #{BuildEvent::Tally::ERROR_KEY}: #{error}" : ""
        "#{parts.empty? ? BuildEvent::Tally::NOTHING : "#{BuildEvent::Tally::TALLY_PREFIX}#{parts.join(" · ")}"}#{ended}"
      end
    end
  end
end

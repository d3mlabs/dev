# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "board"
require_relative "board_model"
require_relative "build_event"
require_relative "build_record"
require_relative "driver_identity"
require_relative "frame"
require_relative "issue_ref"
require_relative "run"
require_relative "state"
require_relative "state_column"
require_relative "stream_facts"
require_relative "terminal_row"

module Dev
  module Plan
    # The words of the board (plans#135): each `Frame` the presenter
    # shows, composed from the model (`BoardModel`: the rows), what the
    # streams say of the driver (`StreamFacts`: the findings, the tally,
    # where the driver is), the presenter's position on the model
    # (`Board`) and what the presenter knows of the driver — the title
    # naming the driver and where it is, each row's caption and sublines
    # in `graph`'s words, the footer (the tally; where the driver is,
    # with what its last pass cost against the hour and the tick it is
    # paced to, plans#136; a lull's count; whose the plan is when the
    # driver observes another identity's or looks at nobody's, dev#1300;
    # or the notice the last key
    # left), the keys line naming the keys that apply to the focused row
    # and the driver's state, a node's facts in full. Pure functions:
    # nothing here is kept between frames, and nothing here knows a
    # terminal — the renderer lays the words out.
    class FrameComposer
      extend T::Sig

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
      REFRESH_KEY = "f refresh"
      REWORK_KEY = "x rework"
      ASSIGN_KEY = "a assign"
      RELEASE_KEY = "u release"
      OPEN_KEY = "o open link"
      QUIT_KEY = "q detach"
      BACK_KEY = "esc back"
      LOG_KEY = "l log"
      ISSUE_KEY = "o open issue"
      PULL_REQUEST_KEY = "O open PR"
      LOG_KEYS = T.let([BACK_KEY, QUIT_KEY].join(KEY_SEPARATOR).freeze, String)
      # What the footer says before the driver's tally: the driver's
      # execution state (dev#1225) — driving, or paused until the flag
      # lifts (`b` on the board, dev#1226).
      DRIVING = BuildEvent::Paused::DRIVING_WORD
      PAUSED = T.let("#{BuildEvent::Paused::PAUSED_WORD} — nothing dispatched until b".freeze, String)
      # What the footer says over a plan nobody drives (plans#139,
      # *driving is claiming*; dev#1300): the claim rides `b`, the act
      # that starts driving — `open` claimed nothing.
      UNOWNED = T.let("#{DriverIdentity::NO_DRIVER} — b claims and drives".freeze, String)
      # What the footer opens with over a plan another identity drives
      # (dev#1300): the board observes — every pass derives and draws the
      # plan and its relays' runs, and starts nothing; `b` is theirs.
      OBSERVING = "observing"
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
      # What separates the title's parts, and the driver's state, the budget line and the paced word in the footer.
      SEPARATOR = " · "
      # What a details fact says of a thing the node has none of.
      NONE = "none"
      # What `worktree:` says of a completed pass whose record names none: the
      # pass removes its worktree with a PR or a closure, and keeps it on a
      # failure (dev#1234).
      REMOVED_WORKTREE = T.let("#{NONE} — removed by the pass".freeze, String)
      # How the details' `marks` fact joins the labels the node carries.
      MARKS_SEPARATOR = ", "

      # @param ref [IssueRef] the driver's ref: what every ref is shortened against — its own row
      #   names it on the board (plans#135, *the plan's root is a row*), so the title does not
      # @param id [String] the driver's dispatch id, the title's last part
      # @param state_column [StateColumn] the state cell, `graph`'s — a details fact's word for a state
      sig { params(ref: IssueRef, id: String, state_column: StateColumn).void }
      def initialize(ref:, id:, state_column: StateColumn.new)
        @ref = ref
        @id = id
        @from = T.let(ref.owner_repo, String)
        @state_column = state_column
      end

      # The board screen.
      #
      # @param model [BoardModel] the rows
      # @param stream [StreamFacts] what the streams say of the driver
      # @param board [Board] folds, focus, scroll — the scroll as given, the caller having settled it
      # @param status [BuildRecord::Status] where the driver is: the title's word, the footer's
      # @param paused [Boolean] whether the driver is paused — as the stream said, or as a key just set it
      # @param notice [String, nil] what the last key left for the footer, in place of the driver's state
      # @param width [Integer] the screen's columns
      # @param height [Integer] the screen's rows
      # @return [Frame]
      sig do
        params(
          model: BoardModel, stream: StreamFacts, board: Board, status: BuildRecord::Status, paused: T::Boolean, notice: T.nilable(String),
          width: Integer, height: Integer,
        ).returns(Frame)
      end
      def board(model, stream, board, status:, paused:, notice:, width:, height:)
        current = board.current(model)
        Frame.new(
          screen: Frame::Screen::Board,
          title: titled(stream, [status.serialize, @id].join(SEPARATOR)),
          footer: notice || footer(model, stream, status, paused),
          keys: board_keys(current, status, paused),
          width: width, height: height,
          rows: board.entries(model).map { |entry| row(model, stream, board, entry, focused: entry.ref == current&.ref) },
          notes: notes(model, stream), scroll: board.scroll,
        )
      end

      # @param stream [StreamFacts]
      # @param entry [Board::Entry]
      # @return [Integer] the screen lines the entry's row takes: its line, its reason's under it, one per finding
      sig { params(stream: StreamFacts, entry: Board::Entry).returns(Integer) }
      def row_height(stream, entry)
        return 1 if entry.pull_request?

        1 + (entry.row.reason ? 1 : 0) + stream.findings_of(entry.row.ref).size
      end

      # A node's details (dev#1226): its state and reason, its plan, its
      # PR with its standing, checks and mergeability, its last run as
      # the run record holds it — outcome, when, exit status, log and
      # worktree — or its page on the forge, the marks the node carries
      # (`held`, `failed`, the hand's `rework` ask; plans#128), and its
      # findings in full.
      #
      # @param stream [StreamFacts]
      # @param row [BoardModel::Row] the node
      # @param run [BuildRecord::RunRecord, nil] the pass's record on this machine, when one was written
      # @param notice [String, nil] what the last key left for the footer
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig do
        params(
          stream: StreamFacts, row: BoardModel::Row, run: T.nilable(BuildRecord::RunRecord), notice: T.nilable(String), width: Integer, height: Integer,
        ).returns(Frame)
      end
      def details(stream, row, run:, notice:, width:, height:)
        findings = stream.findings_of(row.ref)
        facts = [
          Frame::Fact.new(label: "state", text: [@state_column.cell(row.state).rstrip, row.reason].compact.join(" — ")),
          Frame::Fact.new(label: "plan", text: row.plan.relative_to(@from)),
          *pull_request_facts(row),
          *run_facts(row, run),
          Frame::Fact.new(label: "marks", text: row.marks.empty? ? NONE : row.marks.join(MARKS_SEPARATOR)),
          Frame::Fact.new(label: "findings", text: findings_summary(findings)),
        ]
        Frame.new(
          screen: Frame::Screen::Details, title: "#{row.ref.relative_to(@from)}  #{row.title}", footer: notice || "", keys: details_keys(row),
          width: width, height: height, facts: facts, findings: findings.map { |finding| finding_line(finding) },
        )
      end

      # A pass's log.
      #
      # @param ref [IssueRef] the leaf whose log is viewed
      # @param row [BoardModel::Row, nil] its row
      # @param path [Pathname] where the log is
      # @param text [String] the log so far
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig { params(ref: IssueRef, row: T.nilable(BoardModel::Row), path: Pathname, text: String, width: Integer, height: Integer).returns(Frame) }
      def log(ref, row, path:, text:, width:, height:)
        Frame.new(
          screen: Frame::Screen::Log, title: "#{ref.relative_to(@from)}  #{row&.title} — #{path}", footer: "", keys: LOG_KEYS,
          width: width, height: height, text: text,
        )
      end

      # The tally as the log prints it, the kept worktrees aside; the
      # error it ended on, when one, closes it.
      #
      # @param tally [Hash] the tally event
      # @return [String]
      sig { params(tally: T::Hash[String, T.untyped]).returns(String) }
      def tally_line(tally)
        parts = BuildEvent::Tally::REF_KEYS.filter_map do |key|
          refs = T.cast(tally.fetch(key, []), T::Array[String])
          "#{key.tr("_", " ")}: #{refs.map { |ref| IssueRef.parse(ref, default_repo: "").relative_to(@from) }.join(", ")}" unless refs.empty?
        end
        error = tally[BuildEvent::Tally::ERROR_KEY]
        ended = error ? " — #{BuildEvent::Tally::ERROR_KEY}: #{error}" : ""
        "#{parts.empty? ? BuildEvent::Tally::NOTHING : "#{BuildEvent::Tally::TALLY_PREFIX}#{parts.join(SEPARATOR)}"}#{ended}"
      end

      private

      # One entry as a row: the node's — its state, its driver in the
      # column beside it (plans#139, *the driver is a column, not a
      # state*), its ref, the title with its plan when that is no row of
      # the board, a sub-plan's `N of M`, the link — with the reason
      # behind ↳ and each finding behind its glyph under it; or the PR
      # row under a built node (dev#1180): the PR's standing, its ref and
      # its caption. A node the board's driver does not drive is dimmed,
      # and the PR row under it with it.
      #
      # @param model [BoardModel]
      # @param stream [StreamFacts]
      # @param board [Board]
      # @param entry [Board::Entry]
      # @param focused [Boolean] whether the cursor is on it
      # @return [Frame::Row]
      sig { params(model: BoardModel, stream: StreamFacts, board: Board, entry: Board::Entry, focused: T::Boolean).returns(Frame::Row) }
      def row(model, stream, board, entry, focused:)
        row = entry.row
        dimmed = model.anothers?(row)
        pull_request = entry.pull_request
        if pull_request
          return Frame::Row.new(
            mark: pull_request.standing, ref: pull_request.ref.relative_to(@from), caption: pull_request.caption, depth: entry.depth, focused: focused,
            dimmed: dimmed,
          )
        end

        reason = row.reason
        Frame::Row.new(
          mark: row.state, driver: DriverIdentity.cell(row.driver), ref: row.ref.relative_to(@from), caption: caption(model, row), depth: entry.depth,
          focused: focused, fold: fold(model, board, row), dimmed: dimmed,
          sublines: [reason && "#{TerminalRow::SUBLINE_MARK}#{reason}", *stream.findings_of(row.ref).map { |finding| finding_line(finding) }].compact,
        )
      end

      # @param model [BoardModel]
      # @param row [BoardModel::Row]
      # @return [String] the title, then the plan of an external node the board has no row for,
      #   a plan's progress, and the link: the run of a node with a PR row, else its PR or its run
      sig { params(model: BoardModel, row: BoardModel::Row).returns(String) }
      def caption(model, row)
        link = row.pull_request ? row.run : (row.pr || row.run)
        [
          row.title,
          (" (#{row.plan.relative_to(@from)})" if row.external && model.row(row.plan).nil?),
          (" — #{progress(model, row)}" if row.plan?),
          (" — #{link}" if link),
        ].join
      end

      # @param model [BoardModel]
      # @param board [Board]
      # @param row [BoardModel::Row]
      # @return [Frame::Fold] a plan open with children shown, collapsed otherwise; a leaf's none
      sig { params(model: BoardModel, board: Board, row: BoardModel::Row).returns(Frame::Fold) }
      def fold(model, board, row)
        return Frame::Fold::Leaf unless row.plan?

        board.open?(row) && !model.children(row.ref).empty? ? Frame::Fold::Expanded : Frame::Fold::Collapsed
      end

      # @param model [BoardModel]
      # @param row [BoardModel::Row] a plan's
      # @return [String] `N of M`
      sig { params(model: BoardModel, row: BoardModel::Row).returns(String) }
      def progress(model, row)
        done, total = model.progress(row.ref)
        "#{done} of #{total}"
      end

      # @param finding [StreamFacts::Finding]
      # @return [String] `✗ <message>` or `i <message>`
      sig { params(finding: StreamFacts::Finding).returns(String) }
      def finding_line(finding)
        "#{finding.glyph} #{finding.message}"
      end

      # The findings no row carries, under the title: the graph's, and a
      # node's the model has no row for, each naming its ref when it has one.
      #
      # @param model [BoardModel]
      # @param stream [StreamFacts]
      # @return [Array<String>]
      sig { params(model: BoardModel, stream: StreamFacts).returns(T::Array[String]) }
      def notes(model, stream)
        stream.unplaced_findings(model).map { |finding| [finding.glyph, finding.ref&.relative_to(@from), finding.message].compact.join(" ") }
      end

      # @param stream [StreamFacts]
      # @param title [String] the title before the count
      # @return [String] the title, ending `· N findings (M failures)` when any stand
      sig { params(stream: StreamFacts, title: String).returns(String) }
      def titled(stream, title)
        findings = stream.findings
        return title if findings.empty?

        "#{title}#{SEPARATOR}#{count(findings.size, "finding")} (#{count(stream.failures, "failure")})"
      end

      # @param number [Integer]
      # @param word [String] the singular
      # @return [String] `1 finding`, `2 findings`
      sig { params(number: Integer, word: String).returns(String) }
      def count(number, word)
        "#{number} #{word}#{number == 1 ? "" : "s"}"
      end

      # @param model [BoardModel]
      # @param stream [StreamFacts]
      # @param status [BuildRecord::Status]
      # @param paused [Boolean]
      # @return [String] the tally once written; `abandoned` for a driver
      #   that died without one; else where the driver is, with what its
      #   last pass cost against the hour once a pass has said, and the
      #   tick it is paced to while it is
      sig { params(model: BoardModel, stream: StreamFacts, status: BuildRecord::Status, paused: T::Boolean).returns(String) }
      def footer(model, stream, status, paused)
        tally = stream.tally
        return tally_line(tally) if tally
        return ABANDONED if status == BuildRecord::Status::Abandoned

        budget = stream.budget
        paced = stream.paced
        [
          posture(model, stream, paused),
          budget && BuildEvent::Budget.from_h(budget).caption,
          paced && BuildEvent::Paced.from_h(paced).caption,
        ].compact.join(SEPARATOR)
      end

      # @param model [BoardModel]
      # @param stream [StreamFacts]
      # @param paused [Boolean]
      # @return [String] where a live driver is — holding for GitHub's
      #   reset; observing a plan another identity drives, naming them,
      #   or over one nobody drives, which `b` claims (dev#1300); paused,
      #   driving, or driving at a lull
      sig { params(model: BoardModel, stream: StreamFacts, paused: T::Boolean).returns(String) }
      def posture(model, stream, paused)
        waiting = stream.waiting
        return "waiting until #{waiting.fetch("until")} — #{waiting.fetch("reason")}" if waiting

        standing = model.standing
        return standing_line(standing) if standing && (standing.observing || standing.unowned?)
        return PAUSED if paused
        return DRIVING unless model.lull?

        lull = model.lull
        return DRIVING if lull.empty?

        LULL + lull.map { |lull_state, count| "#{count} #{LULL_WORDS.fetch(lull_state).call(count)}" }.join(", ")
      end

      # The footer over a plan the board's driver does not drive
      # (dev#1300): whose it is, or that it is nobody's and `b` claims it.
      #
      # @param standing [BoardModel::Standing] observing, or unowned
      # @return [String] `observing — driver alice, nothing dispatched here`, or `no driver — b claims and drives`
      sig { params(standing: BoardModel::Standing).returns(String) }
      def standing_line(standing)
        driver = standing.driver
        return UNOWNED if driver.nil?

        "#{OBSERVING} — #{driver.caption}, nothing dispatched here"
      end

      # The board's keys line: what every row answers — move, Enter (the
      # details of a leaf, the fold of a sub-plan, the page of a PR row),
      # the folds, the link, detach — with the acts that apply: `h` on a
      # node row that is not held, `r` on a held or failed one, `a` and
      # `u` on any node row (plans#139, dev#1299), `x` on a node whose
      # PR is 💥 or ❌ and on that PR row while the driver runs
      # (dev#1335), `p` while a running driver drives and `b` while it
      # is paused (dev#1226), `f` while it runs (dev#1281).
      #
      # @param entry [Board::Entry, nil] the focused row
      # @param status [BuildRecord::Status]
      # @param paused [Boolean]
      # @return [String]
      sig { params(entry: T.nilable(Board::Entry), status: BuildRecord::Status, paused: T::Boolean).returns(String) }
      def board_keys(entry, status, paused)
        [
          MOVE_KEYS, enter_key(entry), FOLD_KEYS, mark_key(entry), *hand_keys(entry), rework_key(entry), *driver_keys(status, paused),
          OPEN_KEY, QUIT_KEY,
        ].compact.join(KEY_SEPARATOR)
      end

      # @param entry [Board::Entry, nil] the focused row
      # @return [String] what Enter does on it
      sig { params(entry: T.nilable(Board::Entry)).returns(String) }
      def enter_key(entry)
        return ENTER_OPEN if entry&.pull_request?
        return ENTER_FOLD if entry&.row&.plan?

        ENTER_DETAILS
      end

      # @param entry [Board::Entry, nil] the focused row
      # @return [String, nil] `h` on a node row that is not held, `r` on a held or failed one; nothing on a PR row
      sig { params(entry: T.nilable(Board::Entry)).returns(T.nilable(String)) }
      def mark_key(entry)
        return nil if entry.nil? || entry.pull_request?

        [State::Held, State::Failed].include?(entry.row.state) ? RESUME_KEY : HOLD_KEY
      end

      # @param entry [Board::Entry, nil] the focused row
      # @return [Array<String>] `a` and `u` on a node row — its issue handed to the build user,
      #   its driver released (plans#139, dev#1299); nothing on a PR row
      sig { params(entry: T.nilable(Board::Entry)).returns(T::Array[String]) }
      def hand_keys(entry)
        return [] if entry.nil? || entry.pull_request?

        [ASSIGN_KEY, RELEASE_KEY]
      end

      # @param entry [Board::Entry, nil] the focused row
      # @return [String, nil] `x` on a node whose open PR is 💥 conflicting or ❌ red — its own row or
      #   its PR row — whatever the driver's status: the ask is the `rework` label on the node
      #   (plans#128), read by whichever driver next derives it
      sig { params(entry: T.nilable(Board::Entry)).returns(T.nilable(String)) }
      def rework_key(entry)
        standing = entry&.row&.pull_request&.standing
        REWORK_KEY if standing&.reworkable?
      end

      # @param status [BuildRecord::Status]
      # @param paused [Boolean]
      # @return [Array<String>] the keys on the driver while it runs — `p` while it drives, `b` while
      #   it is paused, and `f` — none once it ended: nothing then passes
      sig { params(status: BuildRecord::Status, paused: T::Boolean).returns(T::Array[String]) }
      def driver_keys(status, paused)
        return [] unless status == BuildRecord::Status::Running

        [paused ? BUILD_KEY : PAUSE_KEY, REFRESH_KEY]
      end

      # @param row [BoardModel::Row] the node whose details are shown
      # @return [String] the details screen's keys: the log, the issue, the PR when it has one, back, detach
      sig { params(row: BoardModel::Row).returns(String) }
      def details_keys(row)
        [LOG_KEY, ISSUE_KEY, (PULL_REQUEST_KEY if row.pr), BACK_KEY, QUIT_KEY].compact.join(KEY_SEPARATOR)
      end

      # @param row [BoardModel::Row]
      # @return [Array<Frame::Fact>] the PR's facts: its row as the board draws it, then
      #   mergeability, checks and the patch; its page alone for a merged one; none without
      sig { params(row: BoardModel::Row).returns(T::Array[Frame::Fact]) }
      def pull_request_facts(row)
        pull_request = row.pull_request
        return [Frame::Fact.new(label: "pr", text: row.pr || NONE)] if pull_request.nil?

        [
          Frame::Fact.new(
            label: "pr",
            text: "#{@state_column.standing_cell(pull_request.standing).rstrip}  #{pull_request.ref.relative_to(@from)}  #{pull_request.caption}",
          ),
          Frame::Fact.new(
            label: "",
            text: "mergeable: #{pull_request.mergeable.serialize} · checks: #{pull_request.checks.serialize} · " \
              "workflows patch: #{pull_request.workflows_patch? ? "awaiting an operator push" : "no"}",
          ),
        ]
      end

      # @param row [BoardModel::Row]
      # @param run [BuildRecord::RunRecord, nil]
      # @return [Array<Frame::Fact>] the last run's facts from its record — how it stands and ended,
      #   when, its log and worktree — the one the pass works in while it runs, the kept one after,
      #   `none — removed by the pass` when a completed pass left none; the run's page when it is the
      #   forge's; none without
      sig { params(row: BoardModel::Row, run: T.nilable(BuildRecord::RunRecord)).returns(T::Array[Frame::Fact]) }
      def run_facts(row, run)
        return [Frame::Fact.new(label: "run", text: row.run || NONE)] if run.nil?

        ended = run.ended_at
        [
          Frame::Fact.new(
            label: "run",
            text: [run.status.serialize, run.outcome&.serialize, run.exit_status&.then { |code| "exit #{code}" }, run.run.url].compact.join(SEPARATOR),
          ),
          Frame::Fact.new(
            label: "",
            text: "dispatched #{run.dispatched_at.strftime(BuildRecord::TIME_FORMAT)}#{ended ? " · ended #{ended.strftime(BuildRecord::TIME_FORMAT)}" : ""}",
          ),
          Frame::Fact.new(label: "log", text: run.log&.to_s || NONE),
          Frame::Fact.new(label: "worktree", text: run.worktree&.to_s || (run.status == Run::Status::Completed ? REMOVED_WORKTREE : NONE)),
        ]
      end

      # @param findings [Array<StreamFacts::Finding>] the node's
      # @return [String] `none`, or the count with its failures
      sig { params(findings: T::Array[StreamFacts::Finding]).returns(String) }
      def findings_summary(findings)
        return NONE if findings.empty?

        "#{count(findings.size, "finding")} (#{count(findings.count(&:failure?), "failure")})"
      end
    end
  end
end

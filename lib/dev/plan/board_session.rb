# typed: strict
# frozen_string_literal: true

require_relative "../ui"
require_relative "board"
require_relative "board_renderer"
require_relative "board_state"
require_relative "build_event"
require_relative "build_record"
require_relative "build_records"
require_relative "driver_process"
require_relative "issue_ref"
require_relative "issues"
require_relative "key"
require_relative "node"
require_relative "resumable_mark"
require_relative "run"
require_relative "screen"

module Dev
  module Plan
    # One sitting at the board (dev#1155): the loop that tails a driver's
    # stream — and, as the stream names a sub-plan's dispatch, that
    # driver's own stream, found by the dispatch id among the records —
    # into a `BoardState`, redraws the board on the screen, and answers
    # the keys: the arrows, Space and Enter fold and move (`Board`),
    # Enter on a leaf opens the node's details and Escape closes them,
    # `l` there opens the pass's log (Escape back to the details), `o`
    # opens the row's page, `q` leaves. The same sitting serves a
    # driver in this process (`build --local` on a terminal) and one
    # elsewhere (`dev plan watch`): it knows the driver by its record
    # alone. Detaching from a build still running says how to come
    # back; a build that ended stays on the board, its tally the footer,
    # until `q` — unless the caller says when the build `ended`, as the
    # watcher `build --local` attaches does (dev#1161): the sitting then
    # leaves on the tick it reads so, everything the driver wrote before
    # it ended drawn, for the caller to print the tally on the terminal.
    #
    # `q` is two keys by what is in flight (dev#1227; plans#133): with a
    # pass under way it detaches, the driver building on; with none — a
    # driver opened paused, or one between passes with nothing dispatched
    # — it ends the driver, as `dev plan stop` would: the interrupt to
    # the driver, the board held until its tally lands, the tally printed
    # on the terminal given back. Nothing runs, so nothing is lost, and
    # a driver nobody is building through does not outlive its board. A
    # board over a build already ended, or over a driver already gone,
    # has nothing to stop: `q` leaves.
    #
    # The board acts (dev#1226; plans#133): it holds the store for two
    # label writes and their readbacks — `h` puts `held` on the focused
    # node, `r` takes `held` and `failed` off it, the writes `hold` and
    # `resume` make — and the record for the driver's flag — `p` pauses
    # the driver, `b` lifts the pause, refused while a failure finding
    # stands. The row follows at the driver's next pass; what a key did,
    # or why it was refused, is the footer until the next key. A failing
    # write is that footer line, never a crash. Everything else is the
    # record's.
    class BoardSession
      extend T::Sig

      # How long a tick waits for a key before tailing the streams again.
      POLL_INTERVAL = 0.2

      # How the sitting ended.
      class Outcome < T::Enum
        enums do
          # The operator pressed `q` with a pass in flight, or over a build already over.
          Detached = new("detached")
          # The caller's `ended` answered: the driver is done.
          Ended = new("ended")
          # The operator pressed `q` with nothing in flight: the driver was stopped, and ended.
          Stopped = new("stopped")
        end
      end

      # Whether the driver the board follows is done — a watcher's answer,
      # from the process it holds.
      Ended = T.type_alias { T.proc.returns(T::Boolean) }
      # What stops a driver by pid: `DriverProcess`, or a test's stand-in.
      Drivers = T.type_alias { T.class_of(DriverProcess) }
      # A sitting nobody ends from outside: `q` alone leaves it.
      NEVER_ENDED = T.let(-> { false }, Ended)

      # One stream being followed: where the last read ended.
      class Tail < T::Struct
        const :record, BuildRecord
        # Whether the stream is the board's own driver's (its tally counts)
        const :own, T::Boolean
        prop :offset, Integer, default: 0
      end

      # @param screen [Screen] the terminal
      # @param records [BuildRecords] where a sub-plan's record is found by its dispatch id
      # @param record [BuildRecord] the driver watched
      # @param issues [Issues] the port `h` and `r` write their labels through
      # @param ui [Dev::Ui] where the line on detaching goes, once the screen is given back
      # @param ended [Proc] answers whether the driver is done, asked every
      #   tick; the sitting leaves when it is. Never, by default: `q` alone leaves.
      # @param renderer [BoardRenderer]
      # @param poll_interval [Float] seconds between looks at the streams
      # @param drivers [Class] what `q` stops the driver through, by its pid
      sig do
        params(
          screen: Screen, records: BuildRecords, record: BuildRecord, issues: Issues, ui: Dev::Ui, ended: Ended, renderer: BoardRenderer,
          poll_interval: Float, drivers: Drivers,
        ).void
      end
      def initialize(screen:, records:, record:, issues:, ui:, ended: NEVER_ENDED, renderer: BoardRenderer.new, poll_interval: POLL_INTERVAL,
        drivers: DriverProcess)
        @screen = screen
        @records = records
        @record = record
        @issues = issues
        @ui = ui
        @ended = ended
        @renderer = renderer
        @poll_interval = poll_interval
        @drivers = drivers
        @state = T.let(BoardState.new, BoardState)
        @board = T.let(Board.new, Board)
        @tails = T.let([Tail.new(record: record, own: true)], T::Array[Tail])
        @children = T.let({}, T::Hash[IssueRef, BuildRecord])
        # The node whose details are open, and the one whose log is.
        @detailing = T.let(nil, T.nilable(IssueRef))
        @viewing = T.let(nil, T.nilable(IssueRef))
        # The flag as the last `p` or `b` set it, shown until the stream
        # says the same; nil while the stream's word is the board's.
        @pressed_paused = T.let(nil, T.nilable(T::Boolean))
        # What the last key left for the footer, until the next key.
        @notice = T.let(nil, T.nilable(String))
        # Whether `q` stopped the driver: the sitting then lasts to its tally.
        @stopping = T.let(false, T::Boolean)
      end

      # The sitting: until `q`, or until the driver `ended`.
      #
      # @return [Outcome]
      sig { returns(Outcome) }
      def run
        outcome = @screen.open { attend }
        if outcome == Outcome::Detached
          @ui.note(detached_line) if @state.tally.nil?
        elsif outcome == Outcome::Stopped
          say_stopped
        end
        outcome
      end

      private

      # The loop, on the open screen.
      #
      # @return [Outcome]
      sig { returns(Outcome) }
      def attend
        loop do
          # Asked before the streams are read: a driver writes its tally
          # before it ends, so the tick that finds it ended draws the whole record.
          ended = @ended.call || (@stopping && !@record.alive?)
          ingest
          draw
          return Outcome::Stopped if @stopping && (ended || @state.tally)
          return Outcome::Ended if ended

          key = @screen.read_key(@poll_interval)
          # A stopping driver's end is the next thing: the keys wait for it.
          next if key.nil? || @stopping

          @notice = nil
          outcome = press(key)
          return outcome if outcome
        end
      end

      # Every stream's new events into the state — and, when the state
      # newly names a sub-plan driver whose record exists, that stream
      # too, in the same tick, so the sub-plan's rows appear with its
      # dispatch. A `pause` that says what a key set ends the key's word.
      #
      # @return [void]
      sig { void }
      def ingest
        loop do
          @tails.each do |tail|
            events, offset = tail.record.events_after(tail.offset)
            tail.offset = offset
            events.each { |event| @state.apply(event, own: tail.own) }
          end
          break unless follow_new_children
        end
        @pressed_paused = nil if @pressed_paused == @state.paused?
      end

      # @return [Boolean] whether a sub-plan driver's stream was newly followed
      sig { returns(T::Boolean) }
      def follow_new_children
        unfollowed = @state.sub_plan_dispatches.reject { |ref, _id| @children.key?(ref) }
        found = unfollowed.filter_map do |ref, id|
          child = @records.record(id)
          [ref, child] unless child.nil?
        end
        found.each do |ref, child|
          @children[ref] = child
          @tails << Tail.new(record: child, own: false)
        end
        !found.empty?
      end

      # The board, the details being read, or the log being viewed, at the screen's size now.
      #
      # @return [void]
      sig { void }
      def draw
        rows, columns = @screen.size
        viewing = @viewing
        detailing = @detailing
        lines = if viewing
          log_lines(viewing, rows, columns)
        elsif detailing
          details_lines(detailing, rows, columns)
        else
          @board = @board.scrolled_to_focus(
            @state, height: @renderer.page_height(@state, rows), height_of: ->(entry) { @renderer.entry_height(@state, entry) },
          )
          @renderer.lines(
            @state, @board, from: from, title: title, status: status, paused: paused?, notice: @notice, width: columns, height: rows,
          )
        end
        @screen.draw(lines)
      end

      # @param key [Key]
      # @return [Outcome, nil] set when the key ends the sitting
      sig { params(key: Key).returns(T.nilable(Outcome)) }
      def press(key)
        return quit if key == Key::Quit

        if @viewing
          press_in_log(key)
        elsif @detailing
          press_in_details(key)
        else
          press_on_board(key)
        end
        nil
      end

      # `q`: detach while a pass is in flight, or from a board with
      # nothing left to stop — a build already over, a driver already
      # gone; else stop the driver, as `dev plan stop` would, and stay
      # for its tally. A driver gone between the look and the signal is
      # read as gone on the next tick.
      #
      # @return [Outcome, nil] detached; nil while the stop runs, the
      #   tick that reads the tally ending the sitting as stopped
      sig { returns(T.nilable(Outcome)) }
      def quit
        return Outcome::Detached if @state.tally || @state.in_flight? || !@record.alive?

        @stopping = true
        @notice = "stopping the driver — nothing in flight; its tally follows"
        begin
          @drivers.interrupt(@record.driver.pid)
        rescue Errno::ESRCH
          nil
        end
        nil
      end

      # @param key [Key]
      # @return [void]
      sig { params(key: Key).void }
      def press_on_board(key)
        entry = @board.current(@state)
        case key
        when Key::Enter then press_enter(entry, key)
        when Key::Open then open_page(entry)
        when Key::Hold then hold(entry)
        when Key::Resume then resume(entry)
        when Key::Pause then pause
        when Key::Build then build
        else @board = @board.press(key, @state)
        end
      end

      # Enter: a leaf node's details; a PR row's detail — the comment
      # holding its workflow patch while one waits (dev#1181), else the
      # PR; a sub-plan's fold.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @param key [Key] Enter
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry), key: Key).void }
      def press_enter(entry, key)
        pull_request = entry&.pull_request
        if entry && leaf?(entry)
          @detailing = entry.row.ref
        elsif pull_request
          @screen.open_in_browser(pull_request.detail_page)
        else
          @board = @board.press(key, @state)
        end
      end

      # The details view's keys: `l` the pass's log — or its run's page
      # when the run is on the forge, a dispatched driver's node having
      # no log here (dev#1213) — `o` the issue, `O` the PR when it has
      # one, Escape back to the board.
      #
      # @param key [Key]
      # @return [void]
      sig { params(key: Key).void }
      def press_in_details(key)
        ref = T.must(@detailing)
        row = @state.row(ref)
        case key
        when Key::Escape then @detailing = nil
        when Key::Log then open_log(ref, row)
        when Key::Open then @screen.open_in_browser(ref.url)
        when Key::OpenPullRequest then open_pull_request(ref, row)
        end
      end

      # @param ref [IssueRef] the node whose details are open
      # @param row [BoardState::Row, nil] its row
      # @return [void]
      sig { params(ref: IssueRef, row: T.nilable(BoardState::Row)).void }
      def open_pull_request(ref, row)
        pr = row&.pr
        if pr
          @screen.open_in_browser(pr)
        else
          @notice = "#{ref.relative_to(from)} has no PR"
        end
      end

      # @param key [Key]
      # @return [void]
      sig { params(key: Key).void }
      def press_in_log(key)
        @viewing = nil if key == Key::Escape
      end

      # @param ref [IssueRef] the node whose details are open
      # @param row [BoardState::Row, nil] its row
      # @return [void]
      sig { params(ref: IssueRef, row: T.nilable(BoardState::Row)).void }
      def open_log(ref, row)
        run = row&.run
        run && Run.page?(run) ? @screen.open_in_browser(run) : @viewing = ref
      end

      # @param entry [Board::Entry] the focused row
      # @return [Boolean] whether Enter opens its details: a leaf node's row — not a sub-plan's, not a PR's
      sig { params(entry: Board::Entry).returns(T::Boolean) }
      def leaf?(entry)
        !entry.row.sub_plan && !entry.pull_request?
      end

      # `o`: the focused row's page — the node's issue, or the PR's on its
      # row (dev#1180).
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def open_page(entry)
        @screen.open_in_browser(entry.page) if entry
      end

      # `h`: `held` onto the focused node, the write `dev plan hold`
      # makes, judged by the labels read back; the row follows at the
      # driver's next pass. Nothing on a PR row.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def hold(entry)
        return if entry.nil? || entry.pull_request?

        ref = entry.row.ref
        @notice = written do
          after = @issues.add_labels(ref, [Node::HELD_LABEL])
          next "#{ref.relative_to(from)} does not carry `#{Node::HELD_LABEL}` after the write" unless after.include?(Node::HELD_LABEL)

          "held #{ref.relative_to(from)} — the row follows at the driver's next pass"
        end
      end

      # `r`: `held` and `failed` off the focused node, whichever it
      # carries, the writes `dev plan resume` makes, each judged by the
      # labels read back; the row follows at the driver's next pass.
      # Nothing on a PR row.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def resume(entry)
        return if entry.nil? || entry.pull_request?

        ref = entry.row.ref
        @notice = written do
          labels = @issues.labels(ref)
          marks = ResumableMark::ALL.select { |mark| labels.include?(mark.label) }
          next "#{ref.relative_to(from)} is neither held nor failed" if marks.empty?

          stuck = marks.find { |mark| @issues.remove_label(ref, mark.label).include?(mark.label) }
          next "#{ref.relative_to(from)} still carries `#{stuck.label}` after the write" if stuck

          "resumed #{ref.relative_to(from)} — #{marks.map(&:resumed).join(" and ")}; the row follows at the driver's next pass"
        end
      end

      # A label write's word for the footer: the block's, or the store's
      # refusal — a failing write is a footer line, never a crash.
      #
      # @yieldreturn [String] what the write came to
      # @return [String]
      sig { params(block: T.proc.returns(String)).returns(String) }
      def written(&block)
        block.call
      rescue Issues::Error => e
        e.message
      end

      # `p`: the driver's flag set — the next pass derives and reports and
      # starts nothing — shown at once; the stream's `pause` confirms it.
      #
      # @return [void]
      sig { void }
      def pause
        @record.pause
        @pressed_paused = true
      end

      # `b`: the driver's flag lifted — the next pass dispatches what is
      # ready — unless a failure finding stands: the plan does not build
      # until fixed, and the `✗` rows say where.
      #
      # @return [void]
      sig { void }
      def build
        failures = @state.failures
        if failures.positive?
          @notice = "cannot build — #{failures} failure#{failures == 1 ? "" : "s"}, #{BoardState::Finding::FAILURE_GLYPH} rows"
          return
        end

        @record.unpause
        @pressed_paused = false
      end

      # @return [Boolean] the flag as the last key set it, until the stream says the same; else as the stream said
      sig { returns(T::Boolean) }
      def paused?
        pressed = @pressed_paused
        pressed.nil? ? @state.paused? : pressed
      end

      # @param ref [IssueRef] the leaf whose log is viewed
      # @param rows [Integer]
      # @param columns [Integer]
      # @return [Array<String>]
      sig { params(ref: IssueRef, rows: Integer, columns: Integer).returns(T::Array[String]) }
      def log_lines(ref, rows, columns)
        row = @state.row(ref)
        path = record_of(row).log_path(ref.number)
        text = path.file? ? path.read : ""
        @renderer.log_lines(title: "#{ref.relative_to(from)}  #{row&.title} — #{path}", text: text, width: columns, height: rows)
      end

      # The node's details: its row, its run record from the record of
      # the driver that dispatched it, its findings.
      #
      # @param ref [IssueRef] the leaf whose details are read
      # @param rows [Integer]
      # @param columns [Integer]
      # @return [Array<String>]
      sig { params(ref: IssueRef, rows: Integer, columns: Integer).returns(T::Array[String]) }
      def details_lines(ref, rows, columns)
        # The state keeps every row the stream ever named: a row Enter opened stays one.
        row = T.must(@state.row(ref))
        run = record_of(row).runs.find { |candidate| candidate.ref == ref }
        @renderer.details_lines(@state, row, run: run, from: from, notice: @notice, width: columns, height: rows)
      end

      # @param row [BoardState::Row, nil] a node's row
      # @return [BuildRecord] the record of the driver that dispatched it: its sub-plan's, else the board's own
      sig { params(row: T.nilable(BoardState::Row)).returns(BuildRecord) }
      def record_of(row)
        (row && @children[row.plan]) || @record
      end

      # @return [String] "owner/repo" refs are shortened against: the driver's ref's
      sig { returns(String) }
      def from
        @record.driver.ref.owner_repo
      end

      # @return [String] the first line: the ref, where the driver is, its id
      sig { returns(String) }
      def title
        "#{@record.driver.ref.relative_to(from)} · #{status.serialize} · #{@record.id}"
      end

      # @return [BuildRecord::Status] finished once the tally is read;
      #   else running while the driver lives, abandoned when it does not
      sig { returns(BuildRecord::Status) }
      def status
        return BuildRecord::Status::Finished if @state.tally
        return BuildRecord::Status::Running if @record.alive?

        BuildRecord::Status::Abandoned
      end

      # @return [String] what is said on detaching from a build still running
      sig { returns(String) }
      def detached_line
        "{{i}} detached — the driver keeps building; `dev plan watch #{@record.driver.ref}` re-attaches, " \
          "`dev plan watch` lists this machine's builds."
      end

      # The stopped driver's last word, on the terminal the board gave
      # back: its tally as the log prints it, read off the record — or,
      # from a driver that ended without one, where its log is.
      #
      # @return [void]
      sig { void }
      def say_stopped
        tally = @record.tally
        if tally.nil?
          @ui.note("{{x}} the driver of #{@record.driver.ref} ended without a tally — its log: #{@record.driver_log_path}")
          return
        end

        BuildEvent::Tally.from_h(tally).row(from: from).lines(@ui.width).each { |line| @ui.note(line) }
      end
    end
  end
end

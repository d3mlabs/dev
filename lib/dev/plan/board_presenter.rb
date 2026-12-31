# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "board"
require_relative "board_acts"
require_relative "board_model"
require_relative "board_view"
require_relative "build_event"
require_relative "build_record"
require_relative "build_records"
require_relative "driver_process"
require_relative "frame"
require_relative "frame_composer"
require_relative "graph_reader"
require_relative "issue_ref"
require_relative "key"
require_relative "local_store"
require_relative "run"
require_relative "store"
require_relative "stream_facts"

module Dev
  module Plan
    # The board's presenter (plans#135, *MVP with a passive view*): it
    # owns what the operator sees of a driver's record — the model
    # (`BoardModel`: the rows, derived over the plan files the driver
    # pulls and refreshes and the runs the records hold), what the
    # streams say of the driver (`StreamFacts`: its status, the sub-plan
    # drivers' dispatch ids, the findings, the tally — never a row), the
    # position on the model (`Board`: folds, focus, scroll), which screen
    # is up (the board, a node's details, a pass's log) and of which
    # node, the flag as the last key set it, the notice the last key left
    # — and every key's rule: the arrows, Space and Enter fold and move,
    # Enter on a leaf opens its details and Escape closes them, `l` there
    # opens the pass's log (Escape back to the details), `o` opens the
    # row's page, `O` the PR's, `q` leaves. Each key handler and each
    # tick ends by showing the view the whole frame, computed here; the
    # view draws it and keeps nothing. The host (`BoardSession`) tails
    # the streams into {#on_event}, has the model derived again through
    # {#on_snapshot} when the files moved, ticks {#on_tick}, hands keys
    # to {#on_key}, and returns the {Outcome} the presenter answers.
    #
    # The model is the plan's pulled files behind the store port
    # (dev#1280; plans#135): `LocalStore` over the directory the driver
    # refreshes after each pass, read through the same `GraphReader` and
    # `Derivation` the pass derives with, the runs from
    # `BuildRecords#latest_runs` — so a board attaching late draws the
    # rows from the files, never by replaying the stream. The model
    # changes one way here: a refresh replaces it whole. No key and no
    # event sets a row. A record whose driver predates the files — none
    # for its ref under the directory — draws the stream's rows as the
    # board did before, rebuilt from the stream each tick.
    #
    # `q` is two keys by what is in flight (dev#1227; plans#133): with a
    # pass under way it detaches, the driver building on; with none — a
    # driver opened paused, or one between passes with nothing dispatched
    # — it ends the driver, as `dev plan stop` would: the interrupt to
    # the driver, the board held until its tally lands, the tally said
    # on the terminal given back. Nothing runs, so nothing is lost, and
    # a driver nobody is building through does not outlive its board. A
    # board over a build already ended, or over a driver already gone,
    # has nothing to stop: `q` leaves.
    #
    # The board acts (dev#1226; plans#133) through `BoardActs`, the one
    # service behind the verbs and the keys (dev#1278): `h` is `hold`,
    # `r` is `resume` — the store's label writes and their readbacks —
    # `p` pauses the driver and `b` sets it driving through its record,
    # `b` refused here while a failure finding stands. The row follows
    # at the driver's next pass; what a key did, or why it was refused,
    # is the footer until the next key — the act's result rendered, a
    # refused write that footer line, never a crash. Everything else is
    # the record's.
    class BoardPresenter
      extend T::Sig

      # What joins a label act's line to "the row follows…" on the footer:
      # a hold's line is bare, a resume's already carries its dash.
      ROW_FOLLOWS_AFTER = T.let(
        { BoardActs::Act::Hold => " — ", BoardActs::Act::Resume => "; " }.freeze,
        T::Hash[BoardActs::Act, String],
      )

      # How the sitting ended.
      class Outcome < T::Enum
        enums do
          # The operator pressed `q` with a pass in flight, or over a build already over.
          Detached = new("detached")
          # The host's `ended` answered: the driver is done.
          Ended = new("ended")
          # The operator pressed `q` with nothing in flight: the driver was stopped, and ended.
          Stopped = new("stopped")
        end
      end

      # What stops a driver by pid: `DriverProcess`, or a test's stand-in.
      Drivers = T.type_alias { T.class_of(DriverProcess) }

      # @param view [BoardView] what shows the frames and answers the keys
      # @param record [BuildRecord] the driver watched
      # @param acts [BoardActs] what `h`, `r`, `p` and `b` act through
      # @param records [BuildRecords] where every node's latest run is read: the machine's run records
      # @param drivers [Class] what `q` stops the driver through, by its pid
      # @param plans_dir [Pathname] the pulled plan files the model derives from: the driver's, unless told
      # @param composer [FrameComposer] the frames' words; the record's driver is what they name
      sig do
        params(
          view: BoardView, record: BuildRecord, acts: BoardActs, records: BuildRecords, drivers: Drivers, plans_dir: Pathname, composer: FrameComposer,
        ).void
      end
      def initialize(view:, record:, acts:, records:, drivers: DriverProcess, plans_dir: record.driver.plans_dir,
        composer: FrameComposer.new(ref: record.driver.ref, id: record.id))
        @view = view
        @record = record
        @acts = acts
        @records = records
        @drivers = drivers
        @composer = composer
        @reader = T.let(GraphReader.new(store: LocalStore.new(directory: plans_dir)), GraphReader)
        @stream = T.let(StreamFacts.new, StreamFacts)
        # The rows: none until the first snapshot or tick.
        @model = T.let(BoardModel.new(rows: []), BoardModel)
        # Whether the model is derived over the pulled files; false while
        # the driver's ref has no file there, the rows then the stream's.
        @pulled = T.let(false, T::Boolean)
        @board = T.let(Board.new, Board)
        # Which screen is up, and — for the details and the log — whose node.
        @screen = T.let(Frame::Screen::Board, Frame::Screen)
        @node = T.let(nil, T.nilable(IssueRef))
        # The records whose events the host has handed over, by dispatch
        # id: where a sub-plan node's log and run record are.
        @followed = T.let({}, T::Hash[String, BuildRecord])
        # The flag as the last `p` or `b` set it, shown until the stream
        # says the same; nil while the stream's word is the board's.
        @pressed_paused = T.let(nil, T.nilable(T::Boolean))
        # What the last key left for the footer, until the next key.
        @notice = T.let(nil, T.nilable(String))
        # Whether `q` stopped the driver: the sitting then lasts to its tally.
        @stopping = T.let(false, T::Boolean)
      end

      # @return [Boolean] whether `q` stopped the driver and the board waits for its tally
      sig { returns(T::Boolean) }
      def stopping?
        @stopping
      end

      # @return [Hash{IssueRef => String}] each sub-plan driver's dispatch id the streams have named: what the host tails
      sig { returns(T::Hash[IssueRef, String]) }
      def sub_plan_dispatches
        @stream.sub_plan_dispatches
      end

      # One event of a stream, onto what the board knows of the driver.
      # A `pause` that says what a key set ends the key's word. The
      # stream comes in ticks — a whole backlog on attach — so the frame
      # follows at the tick, not the event: the operator sees a board
      # whole, never half a tick's.
      #
      # @param event [Hash] one object of the stream
      # @param record [BuildRecord] whose stream: the board's own driver's, or a sub-plan driver's the host follows
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped], record: BuildRecord).void }
      def on_event(event, record:)
        @followed[record.id] = record
        @stream.apply(event, own: record.id == @record.id)
        @pressed_paused = nil if @pressed_paused == @stream.paused?
      end

      # The model replaced whole — the rows derived over the pulled files
      # as they now stand and the runs the records hold — and the frame
      # shown. The driver's pass refreshes the files after its events,
      # and the host says so here when they moved: on attach, when the
      # files are there, and after every pass. A details screen whose
      # node the refresh dropped gives way to the board. A record whose
      # driver predates the files keeps the stream's rows.
      #
      # @return [void]
      sig { void }
      def on_snapshot
        @model = derive
        node = @node
        back_to_board if node && @model.row(node).nil?
        show
      end

      # One tick: the frame shown, and whether the sitting is over.
      #
      # @param ended [Boolean] whether the driver is done, as the host read it before the tick's events
      # @return [Outcome, nil] stopped once a `q` that stopped the driver has its tally or its end;
      #   ended when the driver is; nil while the sitting goes on
      sig { params(ended: T::Boolean).returns(T.nilable(Outcome)) }
      def on_tick(ended:)
        # Without files to derive from, the rows are the stream's: the tick reads them as the stream now stands.
        @model = stream_model unless @pulled
        show
        return Outcome::Stopped if @stopping && (ended || @stream.tally)
        return Outcome::Ended if ended

        nil
      end

      # One key: its rule applied, the frame shown.
      #
      # @param key [Key]
      # @return [Outcome, nil] set when the key ends the sitting
      sig { params(key: Key).returns(T.nilable(Outcome)) }
      def on_key(key)
        # A stopping driver's end is the next thing: the keys wait for it.
        outcome = @stopping ? nil : press(key)
        show
        outcome
      end

      # What the sitting says on the terminal given back: how to come
      # back, on detaching from a build still running; the stopped
      # driver's tally as the log prints it, read off the record — or,
      # from a driver that ended without one, where its log is.
      #
      # @param outcome [Outcome] how the sitting ended
      # @param width [Integer, nil] the Ui's columns, for the tally's lines; nil off a terminal, every line whole
      # @return [Array<String>] the lines, Ui markup included; none after a build that ended
      sig { params(outcome: Outcome, width: T.nilable(Integer)).returns(T::Array[String]) }
      def parting_lines(outcome, width:)
        case outcome
        when Outcome::Detached then @stream.tally ? [] : [detached_line]
        when Outcome::Stopped then stopped_lines(width)
        when Outcome::Ended then []
        else T.absurd(outcome)
        end
      end

      private

      # The model over the pulled files: the driver's ref read through
      # the store, the members of its build derived over the reach and
      # the machine's latest run of each node — the plan's own root left
      # out of the runs asked, as `graph` leaves it: its run is the
      # driver's. A ref the store cannot read — no file pulled for it —
      # is a record from before the files: the stream's rows stand.
      #
      # @return [BoardModel]
      # @raise [BuildRecord::MalformedRunError] a run record on this machine of another shape
      sig { returns(BoardModel) }
      def derive
        reach = @reader.reach(@record.driver.ref)
        runs = @records.latest_runs(reach.nodes.keys - [reach.root].compact)
        @pulled = true
        BoardModel.derive(reach: reach, runs: runs, upstream: @record.driver.reach)
      rescue Store::UnreadableError
        @pulled = false
        stream_model
      end

      # @return [BoardModel] the rows as the streams last described them
      sig { returns(BoardModel) }
      def stream_model
        BoardModel.new(rows: @stream.rows)
      end

      # @return [void]
      sig { void }
      def show
        @view.show(frame)
      end

      # The screen that is up, at the view's size now.
      #
      # @return [Frame]
      sig { returns(Frame) }
      def frame
        rows, columns = @view.size
        case @screen
        when Frame::Screen::Board then board_frame(columns, rows)
        when Frame::Screen::Details then details_frame(T.must(@node), columns, rows)
        when Frame::Screen::Log then log_frame(T.must(@node), columns, rows)
        else T.absurd(@screen)
        end
      end

      # The board, scrolled so the focused row is on the page whole.
      #
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig { params(width: Integer, height: Integer).returns(Frame) }
      def board_frame(width, height)
        page = Frame.page_height(height, notes: @stream.unplaced_findings(@model).size)
        @board = @board.scrolled_to_focus(@model, height: page, height_of: ->(entry) { @composer.row_height(@stream, entry) })
        @composer.board(@model, @stream, @board, status: status, paused: paused?, notice: @notice, width: width, height: height)
      end

      # The node's details: its row, its run record from the record of
      # the driver that dispatched it, its findings.
      #
      # @param ref [IssueRef] the leaf whose details are read
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig { params(ref: IssueRef, width: Integer, height: Integer).returns(Frame) }
      def details_frame(ref, width, height)
        # Enter opened a row of the model, and a refresh that drops it closes the details: the row is there.
        row = T.must(@model.row(ref))
        run = record_of(row).runs.find { |candidate| candidate.ref == ref }
        @composer.details(@stream, row, run: run, notice: @notice, width: width, height: height)
      end

      # @param ref [IssueRef] the leaf whose log is viewed
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig { params(ref: IssueRef, width: Integer, height: Integer).returns(Frame) }
      def log_frame(ref, width, height)
        row = @model.row(ref)
        path = record_of(row).log_path(ref.number)
        @composer.log(ref, row, path: path, text: path.file? ? path.read : "", width: width, height: height)
      end

      # @param row [BoardModel::Row, nil] a node's row
      # @return [BuildRecord] the record of the driver that dispatched it: its sub-plan's, else the board's own
      sig { params(row: T.nilable(BoardModel::Row)).returns(BuildRecord) }
      def record_of(row)
        id = row && @stream.sub_plan_dispatches[row.plan]
        (id && @followed[id]) || @record
      end

      # @param key [Key]
      # @return [Outcome, nil] set when the key ends the sitting
      sig { params(key: Key).returns(T.nilable(Outcome)) }
      def press(key)
        @notice = nil
        return quit if key == Key::Quit

        case @screen
        when Frame::Screen::Board then press_on_board(key)
        when Frame::Screen::Details then press_in_details(key)
        when Frame::Screen::Log then press_in_log(key)
        else T.absurd(@screen)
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
        return Outcome::Detached if @stream.tally || @model.in_flight? || !@record.alive?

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
        entry = @board.current(@model)
        case key
        when Key::Enter then press_enter(entry, key)
        when Key::Open then open_page(entry)
        when Key::Hold then hold(entry)
        when Key::Resume then resume(entry)
        when Key::Pause then pause
        when Key::Build then build
        else @board = @board.press(key, @model)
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
          @screen = Frame::Screen::Details
          @node = entry.row.ref
        elsif pull_request
          @view.open(pull_request.detail_page)
        else
          @board = @board.press(key, @model)
        end
      end

      # The details screen's keys: `l` the pass's log — or its run's page
      # when the run is on the forge, a dispatched driver's node having
      # no log here (dev#1213) — `o` the issue, `O` the PR when it has
      # one, Escape back to the board.
      #
      # @param key [Key]
      # @return [void]
      sig { params(key: Key).void }
      def press_in_details(key)
        ref = T.must(@node)
        row = @model.row(ref)
        case key
        when Key::Escape then back_to_board
        when Key::Log then open_log(ref, row)
        when Key::Open then @view.open(ref.url)
        when Key::OpenPullRequest then open_pull_request(ref, row)
        end
      end

      # @return [void]
      sig { void }
      def back_to_board
        @screen = Frame::Screen::Board
        @node = nil
      end

      # @param ref [IssueRef] the node whose details are open
      # @param row [BoardModel::Row, nil] its row
      # @return [void]
      sig { params(ref: IssueRef, row: T.nilable(BoardModel::Row)).void }
      def open_pull_request(ref, row)
        pr = row&.pr
        if pr
          @view.open(pr)
        else
          @notice = "#{ref.relative_to(from)} has no PR"
        end
      end

      # The log screen's one key: Escape back to the details.
      #
      # @param key [Key]
      # @return [void]
      sig { params(key: Key).void }
      def press_in_log(key)
        @screen = Frame::Screen::Details if key == Key::Escape
      end

      # @param ref [IssueRef] the node whose details are open
      # @param row [BoardModel::Row, nil] its row
      # @return [void]
      sig { params(ref: IssueRef, row: T.nilable(BoardModel::Row)).void }
      def open_log(ref, row)
        run = row&.run
        if run && Run.page?(run)
          @view.open(run)
        else
          @screen = Frame::Screen::Log
        end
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
        @view.open(entry.page) if entry
      end

      # `h`: `hold` on the focused node; the row follows at the driver's
      # next pass. Nothing on a PR row.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def hold(entry)
        return if entry.nil? || entry.pull_request?

        @notice = footer_of(@acts.hold(entry.row.ref))
      end

      # `r`: `resume` on the focused node; the row follows at the
      # driver's next pass. Nothing on a PR row.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def resume(entry)
        return if entry.nil? || entry.pull_request?

        @notice = footer_of(@acts.resume(entry.row.ref))
      end

      # A label act's word for the footer: what it came to, and — after a
      # write the row has yet to show — that the row follows.
      #
      # @param result [BoardActs::Acted, BoardActs::Refused]
      # @return [String]
      sig { params(result: BoardActs::Result).returns(String) }
      def footer_of(result)
        line = result.line(from: from)
        return line unless result.is_a?(BoardActs::Acted) && result.written

        "#{line}#{ROW_FOLLOWS_AFTER.fetch(result.act)}the row follows at the driver's next pass"
      end

      # `p`: the driver's flag set — the next pass derives and reports and
      # starts nothing — shown at once; the stream's `pause` confirms it.
      #
      # @return [void]
      sig { void }
      def pause
        flag(@acts.pause(@record))
      end

      # `b`: the driver's flag lifted — the next pass dispatches what is
      # ready — unless a failure finding stands: the plan does not build
      # until fixed, and the `✗` rows say where.
      #
      # @return [void]
      sig { void }
      def build
        failures = @stream.failures
        if failures.positive?
          @notice = "cannot build — #{failures} failure#{failures == 1 ? "" : "s"}, #{StreamFacts::Finding::FAILURE_GLYPH} rows"
          return
        end

        flag(@acts.drive(@record))
      end

      # The record's flag as a key set it, shown at once until the stream
      # says the same; a refused write is the footer's line instead.
      #
      # @param result [BoardActs::Acted, BoardActs::Refused] a pause's or a drive's
      # @return [void]
      sig { params(result: BoardActs::Result).void }
      def flag(result)
        case result
        when BoardActs::Acted then @pressed_paused = result.act == BoardActs::Act::Pause
        when BoardActs::Refused then @notice = result.line(from: from)
        else T.absurd(result)
        end
      end

      # @return [Boolean] the flag as the last key set it, until the stream says the same; else as the stream said
      sig { returns(T::Boolean) }
      def paused?
        pressed = @pressed_paused
        pressed.nil? ? @stream.paused? : pressed
      end

      # @return [String] "owner/repo" refs are shortened against: the driver's ref's
      sig { returns(String) }
      def from
        @record.driver.ref.owner_repo
      end

      # @return [BuildRecord::Status] finished once the tally is read;
      #   else running while the driver lives, abandoned when it does not
      sig { returns(BuildRecord::Status) }
      def status
        return BuildRecord::Status::Finished if @stream.tally
        return BuildRecord::Status::Running if @record.alive?

        BuildRecord::Status::Abandoned
      end

      # @return [String] what is said on detaching from a build still running
      sig { returns(String) }
      def detached_line
        "{{i}} detached — the driver keeps building; `dev plan watch #{@record.driver.ref}` re-attaches, " \
          "`dev plan watch` lists this machine's builds."
      end

      # @param width [Integer, nil] the Ui's columns; nil is no edge
      # @return [Array<String>] the stopped driver's tally, read off the record; where its log is, when it ended without one
      sig { params(width: T.nilable(Integer)).returns(T::Array[String]) }
      def stopped_lines(width)
        tally = @record.tally
        return ["{{x}} the driver of #{@record.driver.ref} ended without a tally — its log: #{@record.driver_log_path}"] if tally.nil?

        BuildEvent::Tally.from_h(tally).row(from: from).lines(width)
      end
    end
  end
end

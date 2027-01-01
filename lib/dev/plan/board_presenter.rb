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
require_relative "reach"
require_relative "run"
require_relative "store"
require_relative "stream_facts"

module Dev
  module Plan
    # The board's presenter (plans#135, *MVP with a passive view*): it
    # owns what the operator sees of a driver's record — the model
    # (`BoardModel`: the rows, derived over the plan files the driver
    # pulls and refreshes and the runs the records hold), what the
    # stream says of the driver (`StreamFacts`: its status, the findings,
    # the tally — never a row), the
    # position on the model (`Board`: folds, focus, scroll), which screen
    # is up (the board, a node's details, a pass's log) and of which
    # node, the flag as the last key set it, the notice the last key left
    # — and every key's rule: the arrows, Space and Enter fold and move,
    # Enter on a leaf opens its details and Escape closes them, `l` there
    # opens the pass's log (Escape back to the details), `o` opens the
    # row's page, `O` the PR's, `q` leaves. Each key handler and each
    # tick ends by showing the view the whole frame, computed here; the
    # view draws it and keeps nothing. The host (`BoardSession`) tails
    # the stream into {#on_event} — the one stream the driver writes,
    # rows at every depth in it (plans#139, *one driver per tree*) — has
    # the model derived again through
    # {#on_snapshot} when the files moved, ticks {#on_tick}, hands keys
    # to {#on_key}, and returns the {Outcome} the presenter answers.
    #
    # The model is the plan's pulled files behind the store port
    # (dev#1280; plans#135): `LocalStore` over the directory the driver
    # refreshes after each pass, read through the same `GraphReader` and
    # `Derivation` the pass derives with, the runs from
    # `BuildRecords#latest_runs`, the flag from the record — so a board
    # attaching late draws the rows from the files, never by replaying
    # the stream. The model changes two ways here: a refresh replaces it
    # whole, and an act applies its readback to it (dev#1281). No key
    # and no event sets a row from a guess. A record whose driver
    # predates the files — none for its ref under the directory — draws
    # the stream's rows as the board did before, rebuilt from the stream
    # each tick.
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
    # `b` refused here while a failure finding stands. Each act is
    # handed the model and the record (dev#1281): a written act applies
    # its readback to the model and touches the driver's wake, so the
    # row reads its derived state — `held`, `ready`, `blocked by …` —
    # and the footer the flag in the same frame, and the driver's next
    # pass, at once, shows the same. What a key did, or why it was
    # refused, is the footer until the next key — the act's result
    # rendered, a refused write that footer line and no row changed,
    # never a crash. `f` touches the wake alone: the driver passes again
    # and the files follow. `x` asks the driver that builds the focused
    # node — its row or its PR row — for a rework of its 💥/❌ PR
    # (dev#1335): `BoardActs#rework` into that driver's record, the
    # act's word the footer, no row changed by the key — the row reads
    # ⏳ from the run record once the driver dispatches, and the PR's
    # standing from GitHub after. `a` hands the focused node to the
    # org's build user and `u` releases its driver (plans#139, dev#1299):
    # `BoardActs#assign` and `#release`, the assignee writes and their
    # readbacks onto the model, the act's word the footer, no hold
    # touched. Everything else is the record's.
    #
    # A board over a plan the driver does not drive is in observe mode
    # (plans#139, *driving is claiming*; dev#1300) — no flag, but what
    # every pass does when the plan's driver is not the identity: the
    # model derives every node under the record's identity, so a leaf
    # another identity drives is a `driven-by` row naming them, their
    # runs listed by name off the records, and nothing dispatches; the
    # footer names the owner, `b` is refused naming them, and `h`, `r`
    # still write the label, `a`, `u` the assignee. Over a plan nobody
    # drives the footer says `b` claims — `open` claimed nothing.
    class BoardPresenter
      extend T::Sig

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
      # @param acts [BoardActs] what `h`, `r`, `p`, `b`, `x`, `a` and `u` act through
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

      # One event of the driver's stream, onto what the board knows of
      # the driver. The stream comes in ticks — a whole backlog on attach
      # — so the frame follows at the tick, not the event: the operator
      # sees a board whole, never half a tick's.
      #
      # @param event [Hash] one object of the stream
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped]).void }
      def on_event(event)
        @stream.apply(event)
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
      # the machine's latest run of each leaf — a plan has no run, so
      # none is asked for, as `graph` asks none (plans#139) — and the
      # flag as the record reads it, under the rework rule the record
      # keeps (dev#1338), so a 💥/❌ PR reads `rework`, *cap spent* or
      # *taken by* as the driver reads it, and under the identity the
      # record keeps (dev#1300), so a leaf another identity drives reads
      # `driven-by` naming them as the driver reads it. A ref the store
      # cannot read — no file pulled for it — is a record from before the
      # files: the stream's rows stand.
      #
      # @return [BoardModel]
      # @raise [BuildRecord::MalformedRunError] a run record on this machine of another shape
      sig { returns(BoardModel) }
      def derive
        reach = @reader.reach(@record.driver.ref)
        runs = @records.latest_runs(reach.leaves)
        @pulled = true
        BoardModel.derive(
          reach: reach, runs: runs, upstream: @record.driver.reach, paused: @record.paused?, rework: @record.driver.rework,
          identity: @record.driver.identity,
        )
      rescue Store::UnreadableError
        @pulled = false
        stream_model
      end

      # @return [BoardModel] the rows as the streams last described them, the flag as the record reads it
      sig { returns(BoardModel) }
      def stream_model
        BoardModel.new(rows: @stream.rows, paused: @record.paused?)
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

      # The node's details: its row, its run record from the driver's
      # record — the one driver dispatched every pass, at any depth — its
      # findings.
      #
      # @param ref [IssueRef] the leaf whose details are read
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig { params(ref: IssueRef, width: Integer, height: Integer).returns(Frame) }
      def details_frame(ref, width, height)
        # Enter opened a row of the model, and a refresh that drops it closes the details: the row is there.
        row = T.must(@model.row(ref))
        run = @record.runs.find { |candidate| candidate.ref == ref }
        @composer.details(@stream, row, run: run, notice: @notice, width: width, height: height, rework_requested: @record.rework_requested?(ref))
      end

      # @param ref [IssueRef] the leaf whose log is viewed
      # @param width [Integer]
      # @param height [Integer]
      # @return [Frame]
      sig { params(ref: IssueRef, width: Integer, height: Integer).returns(Frame) }
      def log_frame(ref, width, height)
        row = @model.row(ref)
        path = @record.log_path(ref.number)
        @composer.log(ref, row, path: path, text: path.file? ? path.read : "", width: width, height: height)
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
        when Key::Refresh then refresh
        when Key::Rework then rework(entry)
        when Key::Assign then assign(entry)
        when Key::Release then release(entry)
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
      # @return [Boolean] whether Enter opens its details: a leaf node's row — not a plan's, not a PR's
      sig { params(entry: Board::Entry).returns(T::Boolean) }
      def leaf?(entry)
        !entry.row.plan? && !entry.pull_request?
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

      # `h`: `hold` on the focused node — the readback onto the model,
      # the driver woken — its word the footer. Nothing on a PR row.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def hold(entry)
        return if entry.nil? || entry.pull_request?

        @notice = @acts.hold(entry.row.ref, model: @model, record: @record).line(from: from)
      end

      # `r`: `resume` on the focused node — the readback onto the model,
      # the driver woken — its word the footer. Nothing on a PR row.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def resume(entry)
        return if entry.nil? || entry.pull_request?

        @notice = @acts.resume(entry.row.ref, model: @model, record: @record).line(from: from)
      end

      # `p`: the driver's flag set — the next pass, at once, derives and
      # reports and starts nothing — the flag read back onto the model.
      #
      # @return [void]
      sig { void }
      def pause
        refuse(@acts.pause(@record, model: @model))
      end

      # `b`: driving from the plan (plans#139, *driving is claiming*) —
      # the plan claimed for the driver's identity when nobody drives it,
      # its marks lifted, the driver's flag lifted so the next pass, at
      # once, dispatches what is ready — unless a failure finding stands:
      # the plan does not build until fixed, and the `✗` rows say where.
      # The act's word is the footer's when it wrote to the plan or was
      # refused: the claim said, the marks lifted, another identity's
      # plan refused naming the login; a flag alone lifted shows as the
      # posture, as `p`'s does. A record from before the identity was
      # kept has nothing to claim with, and a model read off the stream
      # no driver to read; each says so.
      #
      # @return [void]
      sig { void }
      def build
        failures = @stream.failures
        if failures.positive?
          @notice = "cannot build — #{failures} failure#{failures == 1 ? "" : "s"}, #{StreamFacts::Finding::FAILURE_GLYPH} rows"
          return
        end

        plan = @record.driver.ref.relative_to(from)
        identity = @record.driver.identity
        if identity.nil?
          @notice = "cannot build — this driver's record names no identity to claim #{plan} for; `dev plan open #{plan} --local` starts one that does"
          return
        end

        reach = @model.reach
        if reach.nil?
          @notice = "cannot build — no plan files to read #{plan}'s driver from; `f` refreshes them"
          return
        end

        result = @acts.drive(@record.driver.ref, identity: identity, reach: reach, model: @model, record: @record)
        @notice = result.line(from: from) unless result.is_a?(BoardActs::Acted) && result.claimed.nil? && result.lifted.empty?
      end

      # `f`: the driver woken, nothing else — its next pass is at once,
      # and the files it refreshes are the board's next snapshot. A
      # touch the system refuses is the footer's word.
      #
      # @return [void]
      sig { void }
      def refresh
        @record.wake
      rescue SystemCallError => e
        @notice = "the driver of #{@record.driver.ref.relative_to(from)} could not be woken — #{e.message}"
      end

      # `x`: a rework of the focused node — the node's own row or its PR
      # row — asked of the board's driver, which builds every leaf of
      # the tree (dev#1335): the act writes the request into its record,
      # and its word is the footer — the `Acted` line, or why it refused
      # (no open PR, a PR that is a base, a plan's row, a pass in flight,
      # a store that would not answer). No row changes here: the row
      # follows at the driver's next pass. A driver that ended has no
      # next pass, so nothing is written into its record and the footer
      # says what starts one.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def rework(entry)
        return if entry.nil?

        status = @record.status
        unless status == BuildRecord::Status::Running
          plan = @record.driver.ref.relative_to(from)
          @notice = "no driver of #{plan} is running — build #{@record.id} is #{status.serialize}; `dev plan open #{plan} --local` starts one"
          return
        end

        @notice = @acts.rework(entry.row.ref, record: @record).line(from: from)
      end

      # `a`: the focused node's issue — a plan's root, a sub-plan's, a
      # leaf's — handed to the org's build user (plans#139, *the driver
      # is the assignee*; dev#1299): `BoardActs#assign`, the readback
      # onto the model, the driver woken, the act's word the footer. No
      # hold is lifted. Nothing on a PR row; rows read off the stream
      # have no assignees to read, and the footer says what pulls them.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def assign(entry)
        return if entry.nil? || entry.pull_request?

        reach = reach_for(entry.row.ref, "assign")
        return if reach.nil?

        @notice = @acts.assign(entry.row.ref, reach: reach, model: @model, record: @record).line(from: from)
      end

      # `u`: the focused node's driver released (dev#1299) — the driving
      # identity among its own assignees taken off, so a node inherits
      # its plan's driver again and a root becomes nobody's:
      # `BoardActs#release`, the readback onto the model, the driver
      # woken, the act's word the footer. Nothing on a PR row; rows read
      # off the stream have no assignees to read.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry)).void }
      def release(entry)
        return if entry.nil? || entry.pull_request?

        reach = reach_for(entry.row.ref, "release")
        return if reach.nil?

        @notice = @acts.release(entry.row.ref, reach: reach, model: @model, record: @record).line(from: from)
      end

      # The reach an assignee act reads the row's own assignees off — the
      # model's — or, for rows read off the stream, none and the footer's
      # word on what pulls the files.
      #
      # @param ref [IssueRef] the focused row's issue
      # @param verb [String] the act's word for the footer: `assign`, `release`
      # @return [Reach, nil]
      sig { params(ref: IssueRef, verb: String).returns(T.nilable(Reach)) }
      def reach_for(ref, verb)
        reach = @model.reach
        @notice = "cannot #{verb} — no plan files to read #{ref.relative_to(from)}'s assignees from; `f` refreshes them" if reach.nil?
        reach
      end

      # A flag act's word for the footer: the refusal, when it was one —
      # a done act's word is the posture the model now shows.
      #
      # @param result [BoardActs::Acted, BoardActs::Refused] a pause's
      # @return [void]
      sig { params(result: BoardActs::Result).void }
      def refuse(result)
        @notice = result.line(from: from) if result.is_a?(BoardActs::Refused)
      end

      # @return [Boolean] the flag as the model holds it: the record's, as last derived or read back
      sig { returns(T::Boolean) }
      def paused?
        @model.paused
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

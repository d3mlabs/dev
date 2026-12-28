# typed: strict
# frozen_string_literal: true

require_relative "../ui"
require_relative "board"
require_relative "board_renderer"
require_relative "board_state"
require_relative "build_record"
require_relative "build_records"
require_relative "issue_ref"
require_relative "key"
require_relative "run"
require_relative "screen"

module Dev
  module Plan
    # One sitting at the board (dev#1155): the loop that tails a driver's
    # stream — and, as the stream names a sub-plan's dispatch, that
    # driver's own stream, found by the dispatch id among the records —
    # into a `BoardState`, redraws the board on the screen, and answers
    # the keys: the arrows, Space and Enter fold and move (`Board`),
    # Enter on a leaf opens the pass's log and Escape closes it, `o`
    # opens the row's page, `q` detaches. The same sitting serves a
    # driver in this process (`build --local` on a terminal) and one
    # elsewhere (`dev plan watch`): it knows the driver by its record
    # alone. Detaching from a build still running says how to come
    # back; a build that ended stays on the board, its tally the footer,
    # until `q` — unless the caller says when the build `ended`, as the
    # watcher `build --local` attaches does (dev#1161): the sitting then
    # leaves on the tick it reads so, everything the driver wrote before
    # it ended drawn, for the caller to print the tally on the terminal.
    class BoardSession
      extend T::Sig

      # How long a tick waits for a key before tailing the streams again.
      POLL_INTERVAL = 0.2

      # How the sitting ended.
      class Outcome < T::Enum
        enums do
          # The operator pressed `q`.
          Detached = new("detached")
          # The caller's `ended` answered: the driver is done.
          Ended = new("ended")
        end
      end

      # Whether the driver the board follows is done — a watcher's answer,
      # from the process it holds.
      Ended = T.type_alias { T.proc.returns(T::Boolean) }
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
      # @param ui [Dev::Ui] where the line on detaching goes, once the screen is given back
      # @param ended [Proc] answers whether the driver is done, asked every
      #   tick; the sitting leaves when it is. Never, by default: `q` alone leaves.
      # @param renderer [BoardRenderer]
      # @param poll_interval [Float] seconds between looks at the streams
      sig do
        params(
          screen: Screen, records: BuildRecords, record: BuildRecord, ui: Dev::Ui, ended: Ended, renderer: BoardRenderer, poll_interval: Float,
        ).void
      end
      def initialize(screen:, records:, record:, ui:, ended: NEVER_ENDED, renderer: BoardRenderer.new, poll_interval: POLL_INTERVAL)
        @screen = screen
        @records = records
        @record = record
        @ui = ui
        @ended = ended
        @renderer = renderer
        @poll_interval = poll_interval
        @state = T.let(BoardState.new, BoardState)
        @board = T.let(Board.new, Board)
        @tails = T.let([Tail.new(record: record, own: true)], T::Array[Tail])
        @children = T.let({}, T::Hash[IssueRef, BuildRecord])
        @viewing = T.let(nil, T.nilable(IssueRef))
      end

      # The sitting: until `q`, or until the driver `ended`.
      #
      # @return [Outcome]
      sig { returns(Outcome) }
      def run
        outcome = @screen.open { attend }
        @ui.note(detached_line) if outcome == Outcome::Detached && @state.tally.nil?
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
          ended = @ended.call
          ingest
          draw
          return Outcome::Ended if ended

          key = @screen.read_key(@poll_interval)
          next if key.nil?

          outcome = @viewing ? press_in_log(key) : press_on_board(key)
          return outcome if outcome
        end
      end

      # Every stream's new events into the state — and, when the state
      # newly names a sub-plan driver whose record exists, that stream
      # too, in the same tick, so the sub-plan's rows appear with its
      # dispatch.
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

      # The board, or the log being viewed, at the screen's size now.
      #
      # @return [void]
      sig { void }
      def draw
        rows, columns = @screen.size
        viewing = @viewing
        lines = if viewing
          log_lines(viewing, rows, columns)
        else
          @board = @board.scrolled_to_focus(@state, height: @renderer.rows_height(rows), height_of: ->(entry) { @renderer.entry_height(entry) })
          @renderer.lines(@state, @board, from: from, title: title, status: status, width: columns, height: rows)
        end
        @screen.draw(lines)
      end

      # @param key [Key]
      # @return [Outcome, nil] set when the key ends the sitting
      sig { params(key: Key).returns(T.nilable(Outcome)) }
      def press_on_board(key)
        entry = @board.current(@state)
        case key
        when Key::Quit then return Outcome::Detached
        when Key::Enter then press_enter(entry, key)
        when Key::Open then open_page(entry)
        else @board = @board.press(key, @state)
        end
        nil
      end

      # Enter: a leaf node's log — or its run's page when the run is on
      # the forge, a dispatched driver's node having no log here
      # (dev#1213); a PR row's detail — the comment holding its workflow
      # patch while one waits (dev#1181), else the PR; a sub-plan's fold.
      #
      # @param entry [Board::Entry, nil] the focused row
      # @param key [Key] Enter
      # @return [void]
      sig { params(entry: T.nilable(Board::Entry), key: Key).void }
      def press_enter(entry, key)
        pull_request = entry&.pull_request
        if entry && leaf?(entry)
          run = forge_run(entry)
          run ? @screen.open_in_browser(run) : @viewing = entry.row.ref
        elsif pull_request
          @screen.open_in_browser(pull_request.detail_page)
        else
          @board = @board.press(key, @state)
        end
      end

      # @param key [Key]
      # @return [Outcome, nil] set when the key ends the sitting
      sig { params(key: Key).returns(T.nilable(Outcome)) }
      def press_in_log(key)
        case key
        when Key::Quit then return Outcome::Detached
        when Key::Escape then @viewing = nil
        end
        nil
      end

      # @param entry [Board::Entry] the focused row
      # @return [Boolean] whether Enter opens its log: a leaf node's row — not a sub-plan's, not a PR's
      sig { params(entry: Board::Entry).returns(T::Boolean) }
      def leaf?(entry)
        !entry.row.sub_plan && !entry.pull_request?
      end

      # @param entry [Board::Entry] a leaf's row
      # @return [String, nil] its run's page when the run is on the forge;
      #   nil for a run on this machine, whose `local:` record is no page
      sig { params(entry: Board::Entry).returns(T.nilable(String)) }
      def forge_run(entry)
        run = entry.row.run
        run if run && Run.page?(run)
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

      # @param ref [IssueRef] the leaf whose log is viewed
      # @param rows [Integer]
      # @param columns [Integer]
      # @return [Array<String>]
      sig { params(ref: IssueRef, rows: Integer, columns: Integer).returns(T::Array[String]) }
      def log_lines(ref, rows, columns)
        row = @state.row(ref)
        record = (row && @children[row.plan]) || @record
        path = record.log_path(ref.number)
        text = path.file? ? path.read : ""
        @renderer.log_lines(title: "#{ref.relative_to(from)}  #{row&.title} — #{path}", text: text, width: columns, height: rows)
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
    end
  end
end

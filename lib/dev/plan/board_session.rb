# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../ui"
require_relative "board_presenter"
require_relative "board_view"
require_relative "build_record"
require_relative "build_records"
require_relative "pulled_files"

module Dev
  module Plan
    # One sitting at the board (dev#1155), the host of MVP's three (plans#135): it tails the
    # driver's stream — and each sub-plan driver's the stream names, found by dispatch id among
    # the records — into the presenter one event at a time, watches the plan files the driver
    # pulls and refreshes and has the presenter derive its model again when they moved (dev#1280),
    # ticks it, hands it the key the view read, and returns the outcome it answers; every rule of
    # the board is the presenter's, every line drawn the view's, and the presenter's parting word
    # goes on the Ui once the screen is given back. The host knows the driver by its record alone,
    # the same in this process (`build --local`) and elsewhere (`dev plan watch`); a caller that
    # knows when the driver `ended` — the watcher `build --local` attaches (dev#1161) — says so,
    # and the sitting leaves on that tick.
    class BoardSession
      extend T::Sig

      # How long a tick waits for a key before tailing the streams again.
      POLL_INTERVAL = 0.2
      # Whether the driver the board follows is done — a watcher's answer, from the process it holds.
      Ended = T.type_alias { T.proc.returns(T::Boolean) }
      # A sitting nobody ends from outside: `q` alone leaves it.
      NEVER_ENDED = T.let(-> { false }, Ended)

      # @param presenter [BoardPresenter] the board's rules and frames, over `record`
      # @param view [BoardView] where the keys come from
      # @param records [BuildRecords] where a sub-plan's record is found by its dispatch id
      # @param record [BuildRecord] the driver watched
      # @param ui [Dev::Ui] where the presenter's parting word goes, once the screen is given back
      # @param ended [Proc] answers whether the driver is done, asked every tick; never, by default
      # @param poll_interval [Float] seconds between looks at the streams
      # @param plans_dir [Pathname] the pulled plan files the presenter derives from: the driver's, unless told
      sig do
        params(
          presenter: BoardPresenter, view: BoardView, records: BuildRecords, record: BuildRecord, ui: Dev::Ui, ended: Ended, poll_interval: Float,
          plans_dir: Pathname,
        ).void
      end
      def initialize(presenter:, view:, records:, record:, ui:, ended: NEVER_ENDED, poll_interval: POLL_INTERVAL, plans_dir: record.driver.plans_dir)
        @presenter = presenter
        @view = view
        @records = records
        @record = record
        @ui = ui
        @ended = ended
        @poll_interval = poll_interval
        @pulled = T.let(PulledFiles.new(directory: plans_dir), PulledFiles)
        @offsets = T.let({ record => 0 }, T::Hash[BuildRecord, Integer]) # each stream followed, and where its last read ended
      end

      # @return [BoardPresenter::Outcome] how the sitting ended: on `q`, or when the driver `ended`
      sig { returns(BoardPresenter::Outcome) }
      def run
        outcome = @view.showing { attend }
        @presenter.parting_lines(outcome, width: @ui.width).each { |line| @ui.note(line) }
        outcome
      end

      private

      # @return [BoardPresenter::Outcome] the loop's end, on the shown view
      sig { returns(BoardPresenter::Outcome) }
      def attend
        loop do
          # Asked before the streams are read: a driver writes its tally before it ends, so the tick that finds it ended shows it whole.
          ended = @ended.call || (@presenter.stopping? && !@record.alive?)
          ingest
          # The pass writes its files after its events: a tick that finds them moved derives before it draws.
          @presenter.on_snapshot if @pulled.moved?
          outcome = @presenter.on_tick(ended: ended)
          return outcome if outcome

          key = @view.key(timeout: @poll_interval)
          outcome = @presenter.on_key(key) if key
          return outcome if outcome
        end
      end

      # Every stream's new events into the presenter — and, when they newly name a sub-plan
      # driver whose record exists, that stream too, in the same tick, so its rows appear with its dispatch.
      # @return [void]
      sig { void }
      def ingest
        loop do
          @offsets.keys.each do |record|
            events, @offsets[record] = record.events_after(@offsets.fetch(record))
            events.each { |event| @presenter.on_event(event, record: record) }
          end
          break unless follow_new_children
        end
      end

      # @return [Boolean] whether a sub-plan driver's record was newly followed
      sig { returns(T::Boolean) }
      def follow_new_children
        followed = @offsets.keys.map(&:id)
        found = @presenter.sub_plan_dispatches.values.reject { |id| followed.include?(id) }.filter_map { |id| @records.record(id) }
        found.each { |child| @offsets[child] = 0 }
        !found.empty?
      end
    end
  end
end

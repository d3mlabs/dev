# typed: strict
# frozen_string_literal: true

require "set"
require_relative "board_state"
require_relative "issue_ref"
require_relative "key"
require_relative "pull_request"

module Dev
  module Plan
    # Where the operator is on the board (dev#1155): which sub-plans are
    # expanded, which row has the focus (the cursor, on screen) and how
    # far the rows are scrolled — each keyed by ref, so a redraw after the stream moved
    # leaves them where they were. A value: a key press answers the next
    # board, the rows coming from the `BoardState` the press is read
    # against. The rows shown are the containment tree walked top down,
    # a collapsed sub-plan's children left out, a built node's open PR a
    # row of its own under the node (dev#1180).
    class Board
      extend T::Sig

      # One row as shown: the node, how deep in the tree it sits, and —
      # for the PR row under a built node — the PR it shows. A PR row is
      # keyed by the PR's own `owner/repo#n`: GitHub numbers issues and
      # PRs in one sequence, so it never collides with a node's.
      class Entry < T::Struct
        extend T::Sig

        const :row, BoardState::Row
        const :depth, Integer
        const :pull_request, T.nilable(PullRequest), default: nil

        # @return [Boolean] whether this is the PR row under a node
        sig { returns(T::Boolean) }
        def pull_request?
          !pull_request.nil?
        end

        # @return [IssueRef] what the focus names: the node, or the PR
        sig { returns(IssueRef) }
        def ref
          pull_request&.ref || row.ref
        end

        # @return [String] what `o` opens: the PR's page on its row, the node's issue on the node's
        sig { returns(String) }
        def page
          pull_request&.url || row.page
        end
      end

      # The rows an entry takes when the renderer is not asked: one.
      ONE_ROW_EACH = T.let(->(_entry) { 1 }, T.proc.params(entry: Entry).returns(Integer))

      # @return [Set<IssueRef>] the sub-plans shown expanded
      sig { returns(T::Set[IssueRef]) }
      attr_reader :expanded

      # @return [IssueRef, nil] the focused row; the first shown when nil
      sig { returns(T.nilable(IssueRef)) }
      attr_reader :focus

      # @return [Integer] how many shown rows are scrolled off the top
      sig { returns(Integer) }
      attr_reader :scroll

      sig { params(expanded: T::Set[IssueRef], focus: T.nilable(IssueRef), scroll: Integer).void }
      def initialize(expanded: Set.new, focus: nil, scroll: 0)
        @expanded = expanded
        @focus = focus
        @scroll = scroll
      end

      # The rows shown, top down: each root, then — for an expanded
      # sub-plan — its children one level deeper, and theirs; a built
      # node's PR one level under the node, before any children.
      #
      # @param state [BoardState]
      # @return [Array<Entry>]
      sig { params(state: BoardState).returns(T::Array[Entry]) }
      def entries(state)
        state.roots.flat_map { |row| subtree(state, row, 0) }
      end

      # The focused entry: the one the focus names, else the first shown.
      #
      # @param state [BoardState]
      # @return [Entry, nil] nil when nothing is shown
      sig { params(state: BoardState).returns(T.nilable(Entry)) }
      def current(state)
        shown = entries(state)
        shown.find { |entry| entry.ref == @focus } || shown.first
      end

      # The board after a key: the arrows move the focus or fold the
      # sub-plan under it, Space toggles it, Enter on a sub-plan toggles
      # it too (on a leaf, Enter is the session's: it opens the node's
      # details). On
      # a PR row, Left goes to its node and nothing folds. Any other key
      # leaves the board as it is.
      #
      # @param key [Key]
      # @param state [BoardState]
      # @return [Board]
      sig { params(key: Key, state: BoardState).returns(Board) }
      def press(key, state)
        entry = current(state)
        return self if entry.nil?

        case key
        when Key::Up then moved(state, entry, -1)
        when Key::Down then moved(state, entry, 1)
        when Key::Right then foldable?(entry) ? folded(entry.row.ref, open: true) : self
        when Key::Left then left(state, entry)
        when Key::Space, Key::Enter then foldable?(entry) ? folded(entry.row.ref, open: !@expanded.include?(entry.row.ref)) : self
        else self
        end
      end

      # The board scrolled so the focused entry is among the `height` rows
      # shown, whole: up to it when it went above, down until its last
      # row fits when it went below. An entry takes the rows the renderer
      # gives it (`height_of`): one, or two with its reason under it.
      #
      # @param state [BoardState]
      # @param height [Integer] the rows the screen has for entries
      # @param height_of [Proc] the rows an entry takes; one each unless told
      # @return [Board]
      sig { params(state: BoardState, height: Integer, height_of: T.proc.params(entry: Entry).returns(Integer)).returns(Board) }
      def scrolled_to_focus(state, height:, height_of: ONE_ROW_EACH)
        shown = entries(state)
        entry = current(state)
        return self if entry.nil? || height < 1

        index = index_of(shown, entry)
        top = @scroll.clamp(0, [shown.size - 1, 0].max)
        top = index if index < top
        top += 1 while top < index && T.must(shown[top..index]).sum { |shown_entry| height_of.call(shown_entry) } > height
        top == @scroll ? self : Board.new(expanded: @expanded, focus: @focus, scroll: top)
      end

      private

      # @param state [BoardState]
      # @param row [BoardState::Row]
      # @param depth [Integer]
      # @return [Array<Entry>] the row, its PR's when built, then its shown descendants
      sig { params(state: BoardState, row: BoardState::Row, depth: Integer).returns(T::Array[Entry]) }
      def subtree(state, row, depth)
        own = [Entry.new(row: row, depth: depth)]
        pull_request = row.pull_request
        own << Entry.new(row: row, depth: depth + 1, pull_request: pull_request) if pull_request
        return own unless row.sub_plan && @expanded.include?(row.ref)

        own + state.children(row.ref).flat_map { |child| subtree(state, child, depth + 1) }
      end

      # @param entry [Entry]
      # @return [Boolean] whether the entry is a sub-plan's row, which folds
      sig { params(entry: Entry).returns(T::Boolean) }
      def foldable?(entry)
        entry.row.sub_plan && !entry.pull_request?
      end

      # @param state [BoardState]
      # @param entry [Entry] the focused one
      # @return [Board] Left: a PR row to its node, an expanded sub-plan folded, else to the parent
      sig { params(state: BoardState, entry: Entry).returns(Board) }
      def left(state, entry)
        return focused_on(entry.row.ref) if entry.pull_request?
        return folded(entry.row.ref, open: false) if entry.row.sub_plan && @expanded.include?(entry.row.ref)

        to_parent(state, entry)
      end

      # @param state [BoardState]
      # @param entry [Entry] the focused one
      # @param by [Integer] rows down (negative: up)
      # @return [Board] the focus moved, held at the ends
      sig { params(state: BoardState, entry: Entry, by: Integer).returns(Board) }
      def moved(state, entry, by)
        shown = entries(state)
        index = (index_of(shown, entry) + by).clamp(0, shown.size - 1)
        focused_on(T.must(shown[index]).ref)
      end

      # Entries are minted per walk, so one is found among the shown by its ref.
      #
      # @param shown [Array<Entry>]
      # @param entry [Entry]
      # @return [Integer] its place among the shown; the top when it is not there
      sig { params(shown: T::Array[Entry], entry: Entry).returns(Integer) }
      def index_of(shown, entry)
        shown.index { |candidate| candidate.ref == entry.ref } || 0
      end

      # @param ref [IssueRef] a shown entry's
      # @return [Board] the focus on it, folds and scroll as they are
      sig { params(ref: IssueRef).returns(Board) }
      def focused_on(ref)
        Board.new(expanded: @expanded, focus: ref, scroll: @scroll)
      end

      # @param ref [IssueRef] a sub-plan
      # @param open [Boolean] expanded or collapsed
      # @return [Board] the focus on it
      sig { params(ref: IssueRef, open: T::Boolean).returns(Board) }
      def folded(ref, open:)
        expanded = open ? @expanded | [ref] : @expanded - [ref]
        Board.new(expanded: expanded, focus: ref, scroll: @scroll)
      end

      # @param state [BoardState]
      # @param entry [Entry]
      # @return [Board] the focus on the entry's plan when that is a row, else as it is
      sig { params(state: BoardState, entry: Entry).returns(Board) }
      def to_parent(state, entry)
        return self unless state.row(entry.row.plan)

        focused_on(entry.row.plan)
      end
    end
  end
end

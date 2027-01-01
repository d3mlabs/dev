# typed: strict
# frozen_string_literal: true

require_relative "pull_request"
require_relative "state"

module Dev
  module Plan
    # What the board's view draws (plans#135, *MVP with a passive view*):
    # one screen's worth of content, computed whole by the presenter at
    # the size the view answered — the title, the footer, the keys line,
    # and the screen's own content: the board's rows with the notes under
    # its title and how far they are scrolled, a node's facts and
    # findings, a pass's log text. A value: the renderer lays it out as
    # lines and keeps nothing, so a view that shows a frame holds no
    # focus, no fold, no scroll and no row of its own.
    class Frame < T::Struct
      extend T::Sig

      # Which of the board's three screens the frame shows.
      class Screen < T::Enum
        enums do
          Board = new("board")
          Details = new("details")
          Log = new("log")
        end
      end

      # A row's fold mark: a plan's — a root's or a sub-plan's — expanded or collapsed; a leaf's none.
      class Fold < T::Enum
        enums do
          Leaf = new("leaf")
          Expanded = new("expanded")
          Collapsed = new("collapsed")
        end
      end

      # One row of the board screen as shown: what the state column
      # marks it with — a node's state, or the standing of the PR row
      # under a built node — the driver column's cell beside it (a node's
      # driver, `—` for none; blank on a PR row), the ref shortened, the
      # caption after it, how deep in the tree it sits, whether the cursor
      # is on it, its fold mark, whether it is dimmed — a node the board's
      # driver does not drive, and the PR row under one (plans#139, *the
      # driver is a column, not a state*) — and the sublines under it —
      # the reason behind ↳, each finding behind its glyph — each a line
      # of its own.
      class Row < T::Struct
        const :mark, T.any(State, PullRequest::Standing)
        const :driver, String, default: ""
        const :ref, String
        const :caption, String
        const :depth, Integer
        const :focused, T::Boolean
        const :fold, Fold, default: Fold::Leaf
        const :dimmed, T::Boolean, default: false
        const :sublines, T::Array[String], default: []
      end

      # One fact of the details screen: its label — blank for a line that
      # continues the fact above — and its text.
      class Fact < T::Struct
        const :label, String
        const :text, String
      end

      # The lines of a screen that are not content: the title, the footer, the keys.
      CHROME = 3

      class << self
        extend T::Sig

        # @param height [Integer] the screen's rows
        # @return [Integer] the lines under the title for content, at least one
        sig { params(height: Integer).returns(Integer) }
        def body_height(height)
          [height - CHROME, 1].max
        end

        # @param height [Integer] the screen's rows
        # @param notes [Integer] how many notes sit under the title
        # @return [Integer] the body lines left for rows, under the notes, at least one
        sig { params(height: Integer, notes: Integer).returns(Integer) }
        def page_height(height, notes:)
          [body_height(height) - notes, 1].max
        end
      end

      const :screen, Screen
      # The first line, whole.
      const :title, String
      # The line above the keys: the driver's posture or tally, or what the last key left.
      const :footer, String
      # The last line: the keys that apply.
      const :keys, String
      const :width, Integer
      const :height, Integer
      # The board screen: every shown row, top down — the page is cut
      # from them by `scroll` — and the notes under the title, the
      # findings no row carries.
      const :rows, T::Array[Row], default: []
      const :notes, T::Array[String], default: []
      const :scroll, Integer, default: 0
      # The details screen: the node's facts, then its findings, each `<glyph> <message>`.
      const :facts, T::Array[Fact], default: []
      const :findings, T::Array[String], default: []
      # The log screen: the pass's output so far.
      const :text, String, default: ""

      # @return [Integer] the lines under the title for content
      sig { returns(Integer) }
      def body_height
        self.class.body_height(height)
      end

      # @return [Integer] the body lines left for rows, under the notes
      sig { returns(Integer) }
      def page_height
        self.class.page_height(height, notes: notes.size)
      end

      # @return [Array<Row>] the rows on the page: from the scroll, as many as fit whole
      sig { returns(T::Array[Row]) }
      def page
        rows.drop(scroll).take(page_height)
      end
    end
  end
end

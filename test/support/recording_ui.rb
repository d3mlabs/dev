# typed: false
# frozen_string_literal: true

require "dev/ui"
require "stringio"

# A Ui that remembers what the caller said through it — frames opened,
# steps and spins run, notes and echoes handed over — as the caller spoke
# them: titles and names, nesting depth, and the raw markup of each note,
# before any tier renders it. The double for a test about a verb's
# *shape* (which facts sit under which section, which actions own the
# terminal and which run captured), where the plain tier's text would
# blur the structure (plans#52). Everything else is `NoUi`; a test about
# wrapping names the terminal's width (`width:`), since a recording has
# no edge of its own.
class RecordingUi < Dev::NoUi
  # One frame, step, spin, note or echo, in order. A frame's `text` is
  # its title, a step's or spin's its name; `depth` is how many frames
  # were open around it (0 at the top).
  Event = Data.define(:kind, :text, :depth)

  attr_reader :events

  # @param out [IO, StringIO] where the plain lines go
  # @param width [Integer, nil] what `width` answers: the cells a line has, or no edge
  def initialize(out: StringIO.new, width: nil)
    super(out:)
    @out_io = out
    @width = width
    @events = []
    @depth = 0
  end

  # @return [Integer, nil] the width given, unchanged by the frames opened
  def width
    @width
  end

  # What the plain tier printed, when `out` is a StringIO (the default).
  #
  # @return [String]
  def out_text
    @out_io.string
  end

  def frame(title, &block)
    @events << Event.new(kind: :frame, text: title, depth: @depth)
    @depth += 1
    super
  ensure
    @depth -= 1
  end

  def step(name, &block)
    @events << Event.new(kind: :step, text: name, depth: @depth)
    super
  end

  def spin(name, &block)
    @events << Event.new(kind: :spin, text: name, depth: @depth)
    super
  end

  def note(text)
    @events << Event.new(kind: :note, text: text, depth: @depth)
    super
  end

  def echo(text)
    @events << Event.new(kind: :echo, text: text, depth: @depth)
    super
  end

  # The events as `[kind, text, depth]` rows, for a table-shaped assertion.
  #
  # @return [Array<Array>]
  def rows
    @events.map { |event| [event.kind, event.text, event.depth] }
  end
end

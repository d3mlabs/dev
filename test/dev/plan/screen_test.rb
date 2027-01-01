# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "pty"
require "tmpdir"

# `Dev::Plan::Screen` over a real pseudo-terminal (dev#1155): the one
# class that touches the console, driven through `PTY.open` — the slave
# is the terminal the board sees, the master is the operator's side,
# where the test types keys and reads what was drawn. No console is
# mocked; the escape sequences are read back as bytes.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ScreenTest < Minitest::Test
  Key = Dev::Plan::Key
  Screen = Dev::Plan::Screen

  test "attached answers a screen when both ends are terminals, nothing when either is a pipe" do
    Given
    reader, writer = IO.pipe

    When
    on_terminal = PTY.open { |_master, slave| Screen.attached(input: slave, output: slave, host_os: "darwin") }
    on_pipe = PTY.open { |_master, slave| Screen.attached(input: reader, output: slave, host_os: "darwin") }
    on_pipe_out = PTY.open { |_master, slave| Screen.attached(input: slave, output: writer, host_os: "darwin") }

    Then
    on_terminal.is_a?(Screen)
    on_pipe.nil?
    on_pipe_out.nil?

    Cleanup
    reader.close
    writer.close
  end

  test "open enters the alternate screen with the caret hidden and raw mode, draws frames in place, reads keys and resizes, and restores everything on the way out" do
    Given "a pseudo-terminal sized 30 by 100, the screen over its slave"
    master, slave = PTY.open
    master.winsize = [30, 100]
    screen = Screen.new(input: slave, output: slave, opener: "true")
    # the handler in place before the sitting, to be found in place after it
    before = Signal.trap(Screen::RESIZE_SIGNAL, "DEFAULT") || "DEFAULT"
    Signal.trap(Screen::RESIZE_SIGNAL, before)

    When "inside the sitting: a frame, a key typed, a tick with none, a resize, then out"
    inside = screen.open do
      screen.draw(["title", "row"])
      master.write("q")
      pressed = screen.read_key(1.0)
      idle = screen.read_key(0.05)
      Process.kill(Screen::RESIZE_SIGNAL, Process.pid)
      on_resize = screen.read_key(1.0)
      master.write("\e[B")
      arrow = screen.read_key(1.0)
      [screen.size, pressed, idle, on_resize, arrow, slave.echo? ? :cooked : :raw]
    end
    sleep(0.05)
    drawn = master.read_nonblock(4096)
    after = Signal.trap(Screen::RESIZE_SIGNAL, before)

    Then "the size is the pty's, q is Quit, nothing is nil, the resize returns early with nil, the arrow is Down; the bytes bracket the frame"
    inside == [[30, 100], Key::Quit, nil, nil, Key::Down, :raw]
    drawn.start_with?(Screen::ALTERNATE_ON + Screen::CURSOR_HIDE)
    # the pty's output processing may add a carriage return of its own before the newline
    drawn.match?(/#{Regexp.escape(Screen::HOME)}title#{Regexp.escape(Screen::CLEAR_TO_END_OF_LINE)}\r+\nrow#{Regexp.escape(Screen::CLEAR_TO_END_OF_LINE + Screen::CLEAR_BELOW)}/)
    drawn.end_with?(Screen::CURSOR_SHOW + Screen::ALTERNATE_OFF)
    slave.echo?
    after == before

    Cleanup
    slave.close
    master.close
  end

  # A wheel notch in the alternate screen is three arrows in one write; a
  # held arrow piles its repeats up between two ticks. Every key of the
  # read is answered, one per call, the rest without a wait.
  test "read_key answers every key one read delivered, one per call and the following ones at once, before waiting on the terminal again" do
    Given "a terminal whose operator's side writes three Downs and a q at once"
    master, slave = PTY.open
    screen = Screen.new(input: slave, output: slave, opener: "true")
    master.write("\e[B\e[B\e[Bq")

    When "inside the sitting: four reads, then one more with nothing left"
    first, rest, elapsed, idle = screen.open do
      first = screen.read_key(1.0)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      rest = Array.new(3) { screen.read_key(1.0) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      [first, rest, elapsed, screen.read_key(0.05)]
    end

    Then "Down, Down, Down, Quit — the last three without a wait — then nothing"
    first == Key::Down
    rest == [Key::Down, Key::Down, Key::Quit]
    elapsed < 0.5
    idle.nil?

    Cleanup
    slave.close
    master.close
  end

  test "read_key answers nil on an input at its end, as on a tick without a key" do
    Given "an input whose other end is closed"
    reader, writer = IO.pipe
    writer.close
    master, slave = PTY.open
    screen = Screen.new(input: reader, output: slave, opener: "true")

    When
    key = screen.read_key(0.5)

    Then
    key.nil?

    Cleanup
    reader.close
    slave.close
    master.close
  end

  test "size falls back to 24 by 80 when the terminal answers no size, and open_in_browser hands the URL to the opener" do
    Given "a terminal with no size, and an opener that writes what it was handed"
    dir = Dir.mktmpdir("dev-plan-screen-")
    handed = Pathname(dir) / "handed"
    opener = Pathname(dir) / "opener"
    opener.write("#!/bin/sh\nprintf '%s' \"$1\" > #{handed}\n")
    opener.chmod(0o755)
    master, slave = PTY.open
    master.winsize = [0, 0]
    screen = Screen.new(input: slave, output: slave, opener: opener.to_s)

    When
    size = screen.size
    screen.open_in_browser("https://example.test/pull/1")

    Then
    size == [24, 80]
    handed.read == "https://example.test/pull/1"

    Cleanup
    slave.close
    master.close
    FileUtils.rm_rf(dir)
  end
end

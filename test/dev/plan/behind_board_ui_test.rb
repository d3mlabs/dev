# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "support/answering_ui"
require "support/fake_screen"
require "tmpdir"

# `Dev::Plan::BehindBoardUi` (dev#1155): the passes' Ui while a board
# owns the terminal — every word sunk until the sitting ends, every word
# the terminal's after. The session is a real one over a record on disk
# and a fake screen; the terminal an answering Ui that records.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BehindBoardUiTest < Minitest::Test
  REPO = "d3mlabs/demo"

  test "every word is sunk while the sitting is on, and reaches the terminal's Ui — answers included — once it has ended" do
    Given "a screen that, on its first tick, speaks every word through the Ui behind the board and then presses q"
    dir = Dir.mktmpdir("dev-plan-behind-")
    terminal = AnsweringUi.new(answer: true, pick: "b", secret: "s3cret")
    spoken = {}
    screen = FakeScreen.new(then: lambda { |_screen|
      spoken[:silenced] = speak(spoken.fetch(:ui))
      spoken[:rows_meanwhile] = terminal.rows.dup
      Dev::Plan::Key::Quit
    })
    session = session_over(dir, screen)
    spoken[:ui] = Dev::Plan::BehindBoardUi.new(session: session, terminal: terminal)

    When "the sitting runs, then the same words once it is over"
    session.run
    heard = speak(spoken.fetch(:ui))

    Then "nothing reached the terminal meanwhile; the blocks still ran and the answers were the no-terminal ones; after, every word and answer is the terminal's"
    spoken.fetch(:silenced) == [:framed, :spun, :stepped, nil, nil, nil, nil]
    spoken.fetch(:rows_meanwhile) == []
    terminal.rows == [
      [:frame, "a frame", 0], [:note, "inside", 1], [:spin, "a spin", 0], [:step, "a step", 0], [:note, "a note", 0], [:echo, "an echo", 0],
    ]
    heard == [:framed, :spun, :stepped, true, "b", "s3cret", nil]
    terminal.questions.map(&:text) == ["sure?"]
    terminal.choices.map(&:text) == ["which?"]
    terminal.secrets_asked == ["token?"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # Every word of the Ui interface, once; the answers in a row.
  def speak(ui)
    ui.print_header("dev plan build")
    ui.print_remote_crossing(destination: "host", workspace: "ws")
    framed = ui.frame("a frame") do
      ui.note("inside")
      :framed
    end
    spun = ui.spin("a spin") { :spun }
    stepped = ui.step("a step") { :stepped }
    ui.note("a note")
    ui.echo("an echo")
    [framed, spun, stepped, ui.confirm("sure?"), ui.choose("which?", ["a", "b"]), ui.ask_secret("token?"), ui.width]
  end

  # A session over a record on disk, on the screen given.
  def session_over(dir, screen)
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds")
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: Dev::Plan::IssueRef.parse("#{REPO}#1", default_repo: REPO), pid: Process.pid, command: "dev plan build #{REPO}#1 --local", started_at: Time.now,
      checkout: Pathname(dir),
    )
    record = records.create(id: "20261223T100000Z-0001", driver: facts)
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: RecordingUi.new, poll_interval: 0.01)
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_screen"

# The board's terminal adapter (plans#135): `BoardView` over a Screen and
# the renderer — each call of the port one call of the screen's, a frame
# shown drawn as the renderer's lines, nothing kept.
transform!(RSpock::AST::Transformation)
class Dev::Plan::TerminalBoardViewTest < Minitest::Test
  Key = Dev::Plan::Key
  Frame = Dev::Plan::Frame

  test "showing brackets the screen, size and key are the screen's, show draws the frame's lines, open opens the page" do
    Given
    screen = FakeScreen.new(keys: [Key::Down], size: [5, 40])
    view = Dev::Plan::TerminalBoardView.new(screen: screen)
    frame = Frame.new(screen: Frame::Screen::Log, title: "demo#10  Base — /tmp/10.log", footer: "", keys: "esc back · q detach", width: 40, height: 5, text: "one\n")

    When
    answered = view.showing do
      view.show(frame)
      view.open("https://github.com/d3mlabs/demo/issues/10")
      [view.size, view.key(timeout: 0.01), view.key(timeout: 0.01)]
    end

    Then
    answered == [[5, 40], Key::Down, nil]
    screen.opened == 1
    !screen.open?
    screen.frames == [["demo#10  Base — /tmp/10.log", "one", "", "", "esc back · q detach"]]
    screen.urls == ["https://github.com/d3mlabs/demo/issues/10"]
  end
end

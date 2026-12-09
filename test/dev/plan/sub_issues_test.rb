# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SubIssuesTest < Minitest::Test
  def entry(ref, title, state: "open", assignees: [], blocked_by: [])
    Dev::Plan::SubIssues::Entry.new(ref: ref, title: title, state: state, assignees: assignees, blocked_by: blocked_by)
  end

  test "render lists each sub-issue with its state, who holds it, and what blocks it, under the read-only marker" do
    Given "an agent step, a closed one, and a human-held one that is blocked"
    entries = [
      entry("d3mlabs/dev#882", "Snappy: move the Linux groups into the image block"),
      entry("d3mlabs/dev#883", "Mod-base: image block", state: "closed"),
      entry("d3mlabs/dev#884", "Relock every adopter", assignees: ["JPDuchesne"], blocked_by: ["d3mlabs/dev#882", "d3mlabs/dev#883"]),
    ]

    When "rendering"
    text = Dev::Plan::SubIssues.render(entries)

    Then "one line per sub-issue, open as a checkbox, closed ticked, assignees and blockers as suffixes"
    text == <<~MARKDOWN

      #{Dev::Plan::SubIssues::MARKER}
      ## Sub-issues (2 open, 1 closed)

      - [ ] d3mlabs/dev#882 Snappy: move the Linux groups into the image block
      - [x] d3mlabs/dev#883 Mod-base: image block
      - [ ] d3mlabs/dev#884 Relock every adopter — @JPDuchesne — blocked by d3mlabs/dev#882, d3mlabs/dev#883
    MARKDOWN

    Cleanup
    nil
  end

  test "render of no sub-issues is nothing — a plan without a split carries no section" do
    Expect
    Dev::Plan::SubIssues.render([]).nil?

    Cleanup
    nil
  end

  test "split peels the render off a body and leaves a body without one untouched, byte-exact" do
    Given "a body followed by a render"
    body = "# Plan\n\nprose\n"
    render = Dev::Plan::SubIssues.render([entry("d3mlabs/dev#1", "A")])

    Expect
    Dev::Plan::SubIssues.split(body + render) == [body, render]
    Dev::Plan::SubIssues.split(body) == [body, nil]
    Dev::Plan::SubIssues.split("") == ["", nil]

    Cleanup
    nil
  end
end

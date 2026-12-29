# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::CompletionTest < Minitest::Test
  test "a message ending on a `Complete:` line is a completion carrying the text after the colon — #{label}" do
    Expect
    Dev::Plan::Completion.in_message(text) == Dev::Plan::Completion.new(reason: reason)

    Where
    label                                 | text                                                                   | reason
    "the line alone"                      | "Complete: the verb already exists."                                   | "the verb already exists."
    "under a paragraph, trailing newline" | "I read the node.\n\nComplete: dev#1200 shipped the flag in its PR.\n" | "dev#1200 shipped the flag in its PR."
    "padded"                              | "Done.\n  Complete:   the test already covers it.  \n\n"               | "the test already covers it."
  end

  test "a message with no completion parses to none — #{label}" do
    Expect
    Dev::Plan::Completion.in_message(text).nil?

    Where
    label                          | text
    "no line"                      | "There is no code to change here; the work belongs in ai-flow."
    "an empty reason"              | "Nothing to do.\nComplete:"
    "a blank reason"               | "Nothing to do.\nComplete:   \n"
    "not the last line"            | "Complete: it exists.\nBut I also changed my mind."
    "the prefix in another case"   | "complete: it exists."
    "the prefix mid-line"          | "I consider this Complete: it exists."
    "an empty message"             | ""
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The rework count a PR carries (dev#1338): one comment the driver edits,
# read back by its marker — GitHub's fact, never the driver's memory.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ReworkCountTest < Minitest::Test
  Count = Dev::Plan::ReworkCount
  Comment = Dev::Plan::Issues::Comment

  URL = "https://github.com/d3mlabs/dev/pull/30#issuecomment-7"

  def comment(body, id: 7)
    Comment.new(id: id, url: URL, body: body)
  end

  test "the marker says the passes, and `spent` once the cap is: #{marker}" do
    Expect
    Count.marker(passes: passes, spent: spent) == marker
    Count.parse(comment("#{marker}\n🔁 rework")) == Count.new(passes: passes, spent: spent, comment_id: 7, comment_url: URL)

    Where
    passes | spent | marker
    0      | false | "<!-- dev:rework passes:0 -->"
    2      | false | "<!-- dev:rework passes:2 -->"
    3      | true  | "<!-- dev:rework passes:3 spent -->"
  end

  test "parse reads nothing off a comment without the marker: #{label}" do
    Expect
    Count.parse(comment(body)).nil?

    Where
    label                     | body
    "a review"                | "Looks wrong."
    "another of dev's marks"  | "<!-- dev:build-node d3mlabs/dev#1 base:abc -->"
    "a marker with no count"  | "<!-- dev:rework -->"
    "a marker with a word"    | "<!-- dev:rework passes:two -->"
  end

  test "find takes the first comment carrying the marker among a PR's, oldest first; none carrying it is nil" do
    Given
    comments = [
      comment("⏳ building", id: 1),
      comment("#{Count.marker(passes: 1)}\n🔁 rework 1 of 3", id: 2),
      comment("#{Count.marker(passes: 2)}\n🔁 rework 2 of 3", id: 3),
    ]

    Expect
    Count.find(comments) == Count.new(passes: 1, spent: false, comment_id: 2, comment_url: URL)
    Count.find([comment("a review")]).nil?
    Count.find([]).nil?
  end

  test "to_h and from_h round-trip; a count is a value" do
    Given
    count = Count.new(passes: 3, spent: true, comment_id: 7, comment_url: URL)

    Expect
    count.to_h == { "passes" => 3, "spent" => true, "comment_id" => 7, "comment_url" => URL }
    Count.from_h(count.to_h) == count
    count.spent?
    assert_value_semantics(
      count,
      equal_to: Count.new(passes: 3, spent: true, comment_id: 7, comment_url: URL),
      unequal_to: [
        Count.new(passes: 2, spent: true, comment_id: 7, comment_url: URL),
        Count.new(passes: 3, spent: false, comment_id: 7, comment_url: URL),
        Count.new(passes: 3, spent: true, comment_id: 8, comment_url: URL),
      ],
    )
  end

  test "from_h refuses an object of another shape: #{label}" do
    Expect
    assert_raises(error) { Count.from_h(hash) }.is_a?(error)

    Where
    label                 | hash                                                                    | error
    "a key missing"       | { "passes" => 1, "spent" => false, "comment_id" => 7 }                  | KeyError
    "passes as a word"    | { "passes" => "two", "spent" => false, "comment_id" => 7, "comment_url" => URL } | ArgumentError
  end
end

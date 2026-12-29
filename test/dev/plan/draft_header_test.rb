# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::DraftHeaderTest < Minitest::Test
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 1)

  test "split takes the header off a draft and gives the body back; render writes it the same" do
    When
    header, body = Dev::Plan::DraftHeader.split("<!-- ai-flow\nslug: base-v2\nplan: d3mlabs/demo#1\n-->\n# Base\n\nWhy.\n")

    Then
    header.slug == "base-v2"
    header.plan == PLAN
    body == "# Base\n\nWhy.\n"
    header.render == "<!-- ai-flow\nslug: base-v2\nplan: d3mlabs/demo#1\n-->\n"
    Dev::Plan::DraftHeader.new(slug: "base-v2", plan: PLAN).render == header.render
  end

  test "split leaves #{label} whole, with no header" do
    Expect
    Dev::Plan::DraftHeader.split(content) == [nil, content]

    Where
    label                          | content
    "a plain plan file"            | "# Plan\n\nProse.\n"
    "a sync header"                | "<!-- ai-flow\nissue: d3mlabs/demo#1\nsynced_at: 2026-12-19T09:00:00Z\n-->\n# Plan\n"
    "a slug that is not one"       | "<!-- ai-flow\nslug: Base\nplan: d3mlabs/demo#1\n-->\n# Base\n"
    "a plan that is not a ref"     | "<!-- ai-flow\nslug: base\nplan: demo\n-->\n# Base\n"
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SplitStageTest < Minitest::Test
  def draft(basename, title, consumes: [], extra: "")
    lines = consumes.map { |sibling| "- `x` — [d3mlabs/demo#?](#{sibling})" }
    Dev::Plan::NodeDraft.new(
      basename: basename,
      text: "# #{title}\n\nRepo: d3mlabs/demo\n\n#### Consumes\n\n#{lines.join("\n")}\n#{extra}",
    )
  end

  test "write replaces the stage with the drafts, drafts reads them back by name, remove takes one off and the last takes the dir" do
    Given
    dir = Pathname.new(Dir.mktmpdir("split-stage-"))
    stage = Dev::Plan::SplitStage.new(dir: dir / "gh-1")
    stage.write([draft("01-b.plan.md", "B"), draft("00-a.plan.md", "A")])
    stage.write([draft("00-a.plan.md", "A"), draft("02-c.plan.md", "C")])

    When
    read = stage.drafts
    stage.remove(read.fetch(0))
    after_one = stage.staged?
    stage.remove(read.fetch(1))

    Then "the second write replaced the first; the files read back in name order; the dir is gone once empty"
    read.map(&:basename) == ["00-a.plan.md", "02-c.plan.md"]
    read.map(&:title) == ["A", "C"]
    after_one
    !stage.staged?
    !(dir / "gh-1").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an absent stage holds nothing" do
    Expect
    !Dev::Plan::SplitStage.new(dir: Pathname.new("/nonexistent/split")).staged?
    Dev::Plan::SplitStage.new(dir: Pathname.new("/nonexistent/split")).drafts == []
  end

  test "order creates every blocker first, ties by name" do
    Given "c waits on a and b, b on a; d stands alone"
    drafts = [
      draft("02-c.plan.md", "C", consumes: ["00-a.plan.md", "01-b.plan.md"]),
      draft("01-b.plan.md", "B", consumes: ["00-a.plan.md"]),
      draft("00-a.plan.md", "A"),
      draft("03-d.plan.md", "D"),
    ]

    Expect
    Dev::Plan::SplitStage.new(dir: Pathname.new("/x")).order(drafts).map(&:basename) ==
      ["00-a.plan.md", "03-d.plan.md", "01-b.plan.md", "02-c.plan.md"]
  end

  test "order refuses a cycle" do
    When
    Dev::Plan::SplitStage.new(dir: Pathname.new("/x")).order([
      draft("00-a.plan.md", "A", consumes: ["01-b.plan.md"]), draft("01-b.plan.md", "B", consumes: ["00-a.plan.md"]),
    ])

    Then
    e = raises Dev::Plan::SplitStage::CycleError
    e.message.include?("00-a.plan.md, 01-b.plan.md")
  end

  test "order refuses a Consumes naming a draft not in the stage" do
    When
    Dev::Plan::SplitStage.new(dir: Pathname.new("/x")).order([draft("00-a.plan.md", "A", consumes: ["09-z.plan.md"])])

    Then
    e = raises Dev::Plan::NodeDraft::UnresolvedSiblingError
    e.message.include?("00-a.plan.md waits on 09-z.plan.md")
  end

  test "a file that is not a draft is the stage's refusal" do
    Given
    dir = Pathname.new(Dir.mktmpdir("split-stage-"))
    FileUtils.mkdir_p(dir / "gh-1")
    (dir / "gh-1" / "00-x.plan.md").write("no title\n")

    When
    Dev::Plan::SplitStage.new(dir: dir / "gh-1").drafts

    Then
    raises Dev::Plan::NodeDraft::MalformedError

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

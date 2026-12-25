# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan/workflows_patch"

# The workflow patch's text both ways (dev#1181): the comment section a
# pass writes, and the patch read back — off the marker, or off ai-flow's
# `the patch` fold until it adopts the marker.
transform!(RSpock::AST::Transformation)
class Dev::Plan::WorkflowsPatchTest < Minitest::Test
  DIFF = <<~DIFF
    diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
    new file mode 100644
    index 0000000..8b13789
    --- /dev/null
    +++ b/.github/workflows/ci.yml
    @@ -0,0 +1 @@
    +on: push
    diff --git a/.github/workflows/release.yml b/.github/workflows/release.yml
    deleted file mode 100644
    index 8b13789..0000000
    --- a/.github/workflows/release.yml
    +++ /dev/null
    @@ -1 +0,0 @@
    -on: release
  DIFF
  COMMENT_URL = "https://github.com/d3mlabs/demo/issues/12#issuecomment-7"

  test "the section opens with the marker, folds the diff under ai-flow's summary in a diff fence, and reads back as the same patch" do
    Given
    patch = Dev::Plan::WorkflowsPatch.new(diff: DIFF)

    When
    section = patch.section

    Then
    section == "<!-- dev-plan:workflows-patch -->\n<details><summary>the patch</summary>\n\n```diff\n#{DIFF}```\n\n</details>"
    Dev::Plan::WorkflowsPatch.in_comment("> ✅ Built\n\n#{section}") == patch
    patch.files == [".github/workflows/ci.yml", ".github/workflows/release.yml"]
  end

  test "a diff holding backticks is fenced longer than any run inside, and still reads back whole" do
    Given
    diff = "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+run: echo ```` four\n"
    patch = Dev::Plan::WorkflowsPatch.new(diff: diff)

    Expect
    patch.section.lines[3] == "`````diff\n"
    Dev::Plan::WorkflowsPatch.in_comment(patch.section) == patch
  end

  test "a diff without a trailing newline gains one: `git apply` reads a terminated patch" do
    Expect
    Dev::Plan::WorkflowsPatch.new(diff: "diff --git a/x b/x").diff == "diff --git a/x b/x\n"
    Dev::Plan::WorkflowsPatch.new(diff: "diff --git a/x b/x\n").diff == "diff --git a/x b/x\n"
  end

  test "blank text is the typed error: a patch is never empty" do
    When
    error = assert_raises(Dev::Plan::WorkflowsPatch::EmptyPatchError) { Dev::Plan::WorkflowsPatch.new(diff: " \n") }

    Then
    error.message == "the patch is empty"
  end

  test "reading a comment: ai-flow's fold without the marker, CRLF line ends, and comments carrying neither or a fold without a diff" do
    Expect
    Dev::Plan::WorkflowsPatch.in_comment(text)&.diff == diff

    Where
    text | diff
    "✅ **/build**\n\n<details><summary>the patch</summary>\n\n```diff\n#{DIFF}```\n\n</details>" | DIFF
    "<!-- dev-plan:workflows-patch -->\r\n<details><summary>the patch</summary>\r\n\r\n```diff\r\n+a\r\n```\r\n" | "+a\n"
    "Some prose with a ```diff\n+a\n``` block but no anchor" | nil
    "<!-- dev-plan:workflows-patch -->\n<details><summary>the patch</summary>\n\n(too large)\n</details>" | nil
    "" | nil
  end

  test "the PR body's pointer names the comment, and reads back out of a body; a body without one reads nil" do
    Given
    pointer = Dev::Plan::WorkflowsPatch.pointer(COMMENT_URL)

    Expect
    pointer == "<!-- dev-plan:workflows-patch #{COMMENT_URL} -->"
    Dev::Plan::WorkflowsPatch.pointed_comment("Implements it.\n\n#{pointer}\n\nCloses d3mlabs/demo#12") == COMMENT_URL
    Dev::Plan::WorkflowsPatch.pointed_comment("Implements it.\n\nCloses d3mlabs/demo#12").nil?
  end

  test "equality is by diff" do
    Expect
    Dev::Plan::WorkflowsPatch.new(diff: DIFF) == Dev::Plan::WorkflowsPatch.new(diff: DIFF)
    Dev::Plan::WorkflowsPatch.new(diff: DIFF) != Dev::Plan::WorkflowsPatch.new(diff: "+a")
  end
end

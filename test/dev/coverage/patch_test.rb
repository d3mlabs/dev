# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::PatchTest < Minitest::Test
  PATCH = Dev::Coverage::Patch

  # What `git diff -U0` prints for: a file with a one-line change and a
  # three-line addition, a new file, a deleted file, a pure deletion in a
  # third file, a binary file, and a file whose added text begins `++ `.
  DIFF = <<~DIFF
    diff --git a/lib/x.rb b/lib/x.rb
    index 1111111..2222222 100644
    --- a/lib/x.rb
    +++ b/lib/x.rb
    @@ -2 +2 @@ def a
    -  old
    +  new
    @@ -9,0 +10,3 @@ def b
    +  one
    +  two
    +  three
    diff --git a/lib/new.rb b/lib/new.rb
    new file mode 100644
    index 0000000..3333333
    --- /dev/null
    +++ b/lib/new.rb
    @@ -0,0 +1,2 @@
    +first
    +second
    diff --git a/lib/gone.rb b/lib/gone.rb
    deleted file mode 100644
    index 4444444..0000000
    --- a/lib/gone.rb
    +++ /dev/null
    @@ -1,2 +0,0 @@
    -was
    -here
    diff --git a/lib/shrunk.rb b/lib/shrunk.rb
    index 5555555..6666666 100644
    --- a/lib/shrunk.rb
    +++ b/lib/shrunk.rb
    @@ -4 +3,0 @@ def c
    -  dropped
    diff --git a/img.png b/img.png
    index 7777777..8888888 100644
    Binary files a/img.png and b/img.png differ
    diff --git a/notes.md b/notes.md
    index 9999999..aaaaaaa 100644
    --- a/notes.md
    +++ b/notes.md
    @@ -0,0 +1 @@
    +++ b/not-a-file.rb
  DIFF

  test "parse reads the new side of every hunk: one line when the count is omitted, a range otherwise, nothing for a pure deletion" do
    When
    patch = PATCH.parse(DIFF)

    Then "the changed and added lines per file; the deleted, the shrunk and the binary file absent; the `++ ` text a line of notes.md"
    patch.lines == {
      Pathname("lib/x.rb") => [2, 10, 11, 12],
      Pathname("lib/new.rb") => [1, 2],
      Pathname("notes.md") => [1],
    }
    patch.files == [Pathname("lib/x.rb"), Pathname("lib/new.rb"), Pathname("notes.md")]
    patch.size == 7
    !patch.empty?
  end

  test "locations spells every line as file and number, in patch order" do
    Expect
    PATCH.new(lines: { Pathname("a.rb") => [1, 3], Pathname("b.rb") => [2] }).locations ==
      [[Pathname("a.rb"), 1], [Pathname("a.rb"), 3], [Pathname("b.rb"), 2]]
  end

  test "a header whose path contains a space carries git's trailing tab, which is not part of the path" do
    Expect
    PATCH.parse("--- a/with space.rb\t\n+++ b/with space.rb\t\n@@ -1 +1 @@\n-a\n+b\n").files == [Pathname("with space.rb")]
  end

  test "an empty diff is an empty patch" do
    Expect
    PATCH.parse("") == PATCH.new(lines: {})
    PATCH.parse("").empty?
    PATCH.parse("").size == 0
  end

  test "value semantics: patches over the same lines are one patch" do
    Expect
    assert_value_semantics(
      PATCH.new(lines: { Pathname("a.rb") => [1] }),
      equal_to: PATCH.new(lines: { Pathname("a.rb") => [1] }),
      unequal_to: [PATCH.new(lines: { Pathname("a.rb") => [2] }), PATCH.new(lines: {})],
    )
  end
end

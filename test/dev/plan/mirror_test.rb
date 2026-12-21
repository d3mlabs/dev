# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"

# A file dev ships as a repo carries it: whose the copy is, read from the
# marker, and the write that makes it dev's render.
transform!(RSpock::AST::Transformation)
class Dev::Plan::MirrorTest < Minitest::Test
  MARKER = "# mirrored from dev"
  RENDERED = "#{MARKER}\nname: shipped\n".freeze

  def setup
    @root = Pathname(Dir.mktmpdir("plan-mirror-"))
    @mirror = Dev::Plan::Mirror.new(path: @root / "nested" / "copy.yml", rendered: RENDERED, marker: MARKER)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  test "the state reads the copy: #{what}" do
    Given
    if content
      @mirror.path.dirname.mkpath
      @mirror.path.write(content)
    end

    Expect
    @mirror.state == expected

    Where
    what                         | content                    | expected
    "no copy"                    | nil                        | Dev::Plan::Mirror::State::Missing
    "a copy without the marker"  | "name: mine\n"             | Dev::Plan::Mirror::State::RepoOwned
    "the render"                 | RENDERED                   | Dev::Plan::Mirror::State::Current
    "a marked copy that drifted" | "#{MARKER}\nname: older\n" | Dev::Plan::Mirror::State::Stale
  end

  test "write puts the render at the path, making the directory on the way" do
    When
    @mirror.write

    Then
    @mirror.path.read == RENDERED
    @mirror.state == Dev::Plan::Mirror::State::Current
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/lifecycle_fixtures"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::RubygemPackagerTest < Minitest::Test
  include LifecycleFixtures

  # A Shell that stands in for `gem build`: records the call and writes
  # what `--output` names, or fails as asked.
  class GemBuildShell < Dev::Lifecycle::Shell
    Run = Data.define(:argv, :chdir, :env)

    attr_reader :runs

    def initialize(fail: false)
      super()
      @fail = fail
      @runs = []
    end

    def run(argv, chdir:, env: {})
      @runs << Run.new(argv:, chdir:, env:)
      Pathname(argv.fetch(argv.index("--output") + 1)).write("gem bytes") unless @fail
      _pid, status = Process.wait2(Process.spawn(@fail ? "false" : "true"))
      status
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("rubygem-packager-"))
    @stage = @root / "stage"
    @stage.mkpath
    @archive = @root / "store/rspock/rspock"
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  test "the gem's gemspec, `<root>/<name>.gemspec`, is built in its root into the archive path with the .gem extension, and read back: #{what}" do
    Given
    (@stage / root / "#{name}.gemspec").tap { |path| path.dirname.mkpath }.write("Gem::Specification.new")
    (@stage / "other.gemspec").write("") # a sibling gemspec at the stage root is nobody's business
    shell = GemBuildShell.new
    packager = Dev::Lifecycle::RubygemPackager.new(name:, root:, shell:)

    When
    packed = packager.package(target("rspock"), @stage, @archive)

    Then
    packed == Dev::Lifecycle::PackedArchive.new(archive: @root / "store/rspock/rspock.gem")
    packed.archive.read == "gem bytes"
    shell.runs.map(&:argv) == [["gem", "build", "#{name}.gemspec", "--output", (@root / "store/rspock/rspock.gem").to_s]]
    shell.runs.map(&:chdir) == [@stage / root]
    packager.to_s == rendered
    packager == Dev::Lifecycle::RubygemPackager.new(name:, root:)

    Where
    what | name | root | rendered
    "the single gem at the root" | "rspock"        | "."         | "rubygem (rspock)"
    "a renamed gem"              | "ast_transform" | "."         | "rubygem (ast_transform)"
    "a rails-style nested gem"   | "b"             | "gems/b"    | "rubygem (b at gems/b)"
  end

  test "a previous archive is replaced, not rewritten: a release's hard link keeps its bytes" do
    Given
    (@stage / "rspock.gemspec").write("")
    @archive.dirname.mkpath
    previous = @root / "store/rspock/rspock.gem"
    previous.write("old bytes")
    link = @root / "release.gem"
    FileUtils.ln(previous, link)

    When
    Dev::Lifecycle::RubygemPackager.new(name: "rspock", shell: GemBuildShell.new).package(target("rspock"), @stage, @archive)

    Then
    previous.read == "gem bytes"
    link.read == "old bytes"
  end

  test "a stage without the gemspec at `<root>/<name>.gemspec` is refused by name before anything runs, whatever else the stage holds: #{what}" do
    Given
    others.each { |path| (@stage / path).tap { |p| p.dirname.mkpath }.write("") }
    shell = GemBuildShell.new

    When
    Dev::Lifecycle::RubygemPackager.new(name:, root:, shell:).package(target("rspock"), @stage, @archive)

    Then
    e = raises Dev::Lifecycle::RubygemPackager::NoGemspecError
    e.message == "rubygem: #{@stage / root / "#{name}.gemspec"} does not exist — `dev deps update` writes it from `packager: { rubygem: { name: #{name.inspect}, root: #{root.inspect} } }`"
    shell.runs == []

    Where
    what                              | name     | root     | others
    "an empty stage"                  | "rspock" | "."      | []
    "a gemspec under another name"    | "rspock" | "."      | ["other.gemspec"]
    "the gemspec at the wrong root"   | "b"      | "gems/b" | ["b.gemspec"]
  end

  test "a failed gem build is the error, with the exit named" do
    Given
    (@stage / "rspock.gemspec").write("")

    When
    Dev::Lifecycle::RubygemPackager.new(name: "rspock", shell: GemBuildShell.new(fail: true)).package(target("rspock"), @stage, @archive)

    Then
    e = raises Dev::Lifecycle::RubygemPackager::GemBuildFailedError
    e.message == "rubygem: `gem build rspock.gemspec` exited 1"
  end
end

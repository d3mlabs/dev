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

  test "the one gemspec in the stage is built there, into the archive path with the .gem extension, and read back" do
    Given
    (@stage / "rspock.gemspec").write("Gem::Specification.new")
    shell = GemBuildShell.new
    packager = Dev::Lifecycle::RubygemPackager.new(shell:)

    When
    packed = packager.package(target("rspock"), @stage, @archive)

    Then
    packed == Dev::Lifecycle::PackedArchive.new(archive: @root / "store/rspock/rspock.gem")
    packed.archive.read == "gem bytes"
    shell.runs.map(&:argv) == [["gem", "build", "rspock.gemspec", "--output", (@root / "store/rspock/rspock.gem").to_s]]
    shell.runs.map(&:chdir) == [@stage]
    packager.to_s == "rubygem"
    packager == Dev::Lifecycle::RubygemPackager.new
  end

  test "a declared gemspec: is built whatever else the stage holds, and renders on the packager" do
    Given
    (@stage / "lib").mkpath
    (@stage / "lib/x.gemspec").write("")
    (@stage / "rspock.gemspec").write("")
    (@stage / "other.gemspec").write("")
    shell = GemBuildShell.new
    packager = Dev::Lifecycle::RubygemPackager.new(gemspec: "lib/x.gemspec", shell:)

    When
    packed = packager.package(target("rspock"), @stage, @archive)

    Then
    packed.archive == @root / "store/rspock/rspock.gem"
    shell.runs.map(&:argv) == [["gem", "build", "lib/x.gemspec", "--output", (@root / "store/rspock/rspock.gem").to_s]]
    packager.to_s == "rubygem (lib/x.gemspec)"
    packager != Dev::Lifecycle::RubygemPackager.new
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
    Dev::Lifecycle::RubygemPackager.new(shell: GemBuildShell.new).package(target("rspock"), @stage, @archive)

    Then
    previous.read == "gem bytes"
    link.read == "old bytes"
  end

  test "a stage with no gemspec, or more than one, is refused before anything runs: #{what}" do
    Given
    gemspecs.each { |name| (@stage / name).write("") }
    shell = GemBuildShell.new

    When
    Dev::Lifecycle::RubygemPackager.new(shell:).package(target("rspock"), @stage, @archive)

    Then
    e = raises error
    e.message == "rubygem: #{@stage} #{message}"
    shell.runs == []

    Where
    what      | gemspecs                             | error                                               | message
    "none"    | []                                   | Dev::Lifecycle::RubygemPackager::NoGemspecError     | "holds no *.gemspec; declare `packager: { rubygem: { gemspec: <path> } }` when it lives elsewhere"
    "several" | ["a.gemspec", "b.gemspec"]           | Dev::Lifecycle::RubygemPackager::AmbiguousGemspecError | "holds 2 gemspecs (a.gemspec, b.gemspec); declare `packager: { rubygem: { gemspec: <path> } }`"
  end

  test "a declared gemspec: the stage does not hold is refused by name" do
    Given
    shell = GemBuildShell.new

    When
    Dev::Lifecycle::RubygemPackager.new(gemspec: "lib/x.gemspec", shell:).package(target("rspock"), @stage, @archive)

    Then
    e = raises Dev::Lifecycle::RubygemPackager::NoGemspecError
    e.message == "rubygem: #{@stage / "lib/x.gemspec"} does not exist (`gemspec: lib/x.gemspec`)"
    shell.runs == []
  end

  test "a failed gem build is the error, with the exit named" do
    Given
    (@stage / "rspock.gemspec").write("")

    When
    Dev::Lifecycle::RubygemPackager.new(shell: GemBuildShell.new(fail: true)).package(target("rspock"), @stage, @archive)

    Then
    e = raises Dev::Lifecycle::RubygemPackager::GemBuildFailedError
    e.message == "rubygem: `gem build rspock.gemspec` exited 1"
  end
end

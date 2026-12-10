# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/formula_file"
require "fileutils"
require "pathname"
require "tmpdir"
require "uri"

transform!(RSpock::AST::Transformation)
class Dev::Deps::FormulaFileTest < Minitest::Test
  SPEC = Dev::Deps::FormulaFile::StableSpec

  # dev-core.rb's shape: a stable spec, then vendored resources with their
  # own url/sha256 pairs, and an em dash in a comment.
  FORMULA = <<~RUBY
    # Global dev CLI — the org-blank tool.
    class DevCore < Formula
      desc "Find repo with dev.yml and run declared commands"
      homepage "https://github.com/d3mlabs/dev"
      url "https://github.com/d3mlabs/dev/archive/refs/tags/v0.7.13.tar.gz"
      sha256 "6e1217f48a323da2e4dd1fac4c7e7d761aa60b39b0e4f2afb784459d5fc1f493"

      depends_on "gh"

      resource "cli-ui" do
        url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"
        sha256 "e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35"
      end
    end
  RUBY

  ASSET = "https://github.com/d3mlabs/dev/releases/download/v0.8.0/dev-core-0.8.0.zip"
  SHA = "ab" * 32

  def setup
    @dir = Pathname(Dir.mktmpdir("formula-file-"))
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  def formula(contents = FORMULA, name: "dev-core")
    path = @dir / "#{name}.rb"
    path.write(contents, encoding: "UTF-8")
    Dev::Deps::FormulaFile.new(path:)
  end

  test "dependencies are the formula's depends_on names as brew resolves them — the last segment of a tap-qualified name — in file order, blocks included (dev#531)" do
    Given
    file = formula(<<~RUBY, name: "dev")
      class Dev < Formula
        url "https://example.com/dev-0.8.0.zip"
        sha256 "#{SHA}"

        depends_on "d3mlabs/d3mlabs/dev-core"
        depends_on "gh" => :build
        depends_on "ruby"

        on_macos do
          depends_on "colima"
        end

        resource "cli-ui" do
          url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"
        end
      end
    RUBY

    Expect
    file.dependencies == %w[dev-core gh ruby colima]
  end

  test "a formula with no depends_on has no dependencies" do
    Expect
    formula(FORMULA.sub("  depends_on \"gh\"\n", "")).dependencies == []
  end

  test "the stable spec is the first url and the sha256 that follows it; the name is the file's" do
    Given
    file = formula

    Expect
    file.name == "dev-core"
    file.stable_spec == SPEC.new(
      url: URI.parse("https://github.com/d3mlabs/dev/archive/refs/tags/v0.7.13.tar.gz"),
      sha256: "6e1217f48a323da2e4dd1fac4c7e7d761aa60b39b0e4f2afb784459d5fc1f493",
    )
  end

  test "write_stable_spec rewrites those two lines only: a resource's sha256, the indentation, the comment's em dash and the ending stay" do
    Given
    file = formula

    When
    file.write_stable_spec(SPEC.new(url: URI.parse(ASSET), sha256: SHA))

    Then "the file is the same but for the two lines, and reads back as the new spec"
    file.path.read(encoding: "UTF-8") == FORMULA
      .sub("https://github.com/d3mlabs/dev/archive/refs/tags/v0.7.13.tar.gz", ASSET)
      .sub("6e1217f48a323da2e4dd1fac4c7e7d761aa60b39b0e4f2afb784459d5fc1f493", SHA)
    file.stable_spec == SPEC.new(url: URI.parse(ASSET), sha256: SHA)
  end

  test "a formula whose stable spec is a source tarball moves to a release asset by the same rewrite — the url's shape is not anchored" do
    Given "a formula already pointing at a release asset of another version"
    file = formula(FORMULA.sub("https://github.com/d3mlabs/dev/archive/refs/tags/v0.7.13.tar.gz", ASSET.sub("0.8.0", "0.7.14")))

    When
    file.write_stable_spec(SPEC.new(url: URI.parse(ASSET), sha256: SHA))

    Then
    file.stable_spec.url == URI.parse(ASSET)
  end

  test "a file with #{what} has no stable spec" do
    Given
    file = formula(contents)

    When
    file.stable_spec

    Then
    error = raises(Dev::Deps::FormulaFile::NoStableSpecError)
    error.message.include?(file.path.to_s)

    Where
    what                                  | contents
    "no url line"                         | "class Dev < Formula\n  desc \"x\"\nend\n"
    "a url and no sha256 after it"        | "class Dev < Formula\n  url \"https://x/a.zip\"\n  depends_on \"gh\"\nend\n"
    "two urls before the first sha256"    | "class Dev < Formula\n  url \"https://x/a.zip\"\n  mirror \"y\"\n  url \"https://x/b.zip\"\n  sha256 \"#{"ab" * 32}\"\nend\n"
  end

  # dev-core.rb's install, once it opts its region in (dev#914): the gem
  # vendoring is the author's, the region between the markers is dev's.
  INSTALL = <<~RUBY.freeze
    class DevCore < Formula
      url "https://example.com/dev-core-0.8.0.zip"
      sha256 "#{SHA}"

      def install
        ENV["GEM_HOME"] = libexec
        # dev:install
        (libexec/"dev").install "bin", "lib"
        bin.install_symlink libexec/"dev/bin/dev"
        # dev:end
        ohai "done"
      end
    end
  RUBY

  REGION = Dev::Deps::FormulaFile::Region

  test "the install region is what lies between the `# dev:install` and `# dev:end` markers, dedented by the opening marker's indent" do
    Expect
    formula(INSTALL).region(REGION::Install) == ['(libexec/"dev").install "bin", "lib"', 'bin.install_symlink libexec/"dev/bin/dev"']
  end

  test "a formula without the markers has no install region: its `def install` is the author's" do
    Expect
    formula.region(REGION::Install).nil?
  end

  test "write_region replaces the region's lines only, at the opening marker's indent: the markers, what is around them and the rest of the file stay" do
    Given
    file = formula(INSTALL)

    When
    file.write_region(REGION::Install, ["# rendered", '(libexec/"dev-core").install Dir["*"]'])

    Then
    file.path.read(encoding: "UTF-8") == INSTALL.sub(
      "    (libexec/\"dev\").install \"bin\", \"lib\"\n    bin.install_symlink libexec/\"dev/bin/dev\"\n",
      "    # rendered\n    (libexec/\"dev-core\").install Dir[\"*\"]\n",
    )
    file.region(REGION::Install) == ["# rendered", '(libexec/"dev-core").install Dir["*"]']
  end

  test "an empty region — the markers back to back, as the author first writes them — reads as empty and takes a render" do
    Given
    file = formula(INSTALL.sub("    (libexec/\"dev\").install \"bin\", \"lib\"\n    bin.install_symlink libexec/\"dev/bin/dev\"\n", ""))

    When
    before = file.region(REGION::Install)
    file.write_region(REGION::Install, ["x"])

    Then
    before == []
    file.region(REGION::Install) == ["x"]
  end

  test "a `# dev:install` marker with no `# dev:end` after it is refused, naming the file and the line" do
    Given
    file = formula(INSTALL.sub("    # dev:end\n", ""))

    When
    file.region(REGION::Install)

    Then
    e = raises(Dev::Deps::FormulaFile::UnterminatedRegionError)
    e.message.include?("dev-core.rb")
    e.message.include?("line 7")
    e.message.include?("# dev:end")
  end

  test "writing a region into a formula that has none is refused with the markers named as the fix" do
    When
    formula.write_region(REGION::Install, ["x"])

    Then
    e = raises(Dev::Deps::FormulaFile::NoRegionError)
    e.message.include?("# dev:install")
    e.message.include?("# dev:end")
  end

  # A formula with its three regions: the dependency edges, the vendored
  # resources and the install, each between its own markers; the author's
  # lines around them.
  REGIONS = <<~RUBY.freeze
    class DevCore < Formula
      desc "The tool"
      url "https://example.com/dev-core-0.8.0.zip"
      sha256 "#{SHA}"

      # dev:deps
      depends_on "gh"
      # dev:end

      uses_from_macos "zip"

      # dev:resources
      resource "cli-ui" do
        url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"
        sha256 "e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35"
      end
      # dev:end

      def install
        # dev:install
        (libexec/"dev-core").install Dir["*"]
        # dev:end
      end
    end
  RUBY

  test "each region is its own: the `# dev:deps`, `# dev:resources` and `# dev:install` markers each close at their own `# dev:end`, and a write to one leaves the others" do
    Given
    file = formula(REGIONS)

    When
    file.write_region(REGION::Deps, ['depends_on "gh"', 'depends_on "git"'])

    Then
    file.region(REGION::Deps) == ['depends_on "gh"', 'depends_on "git"']
    file.region(REGION::Resources) == ['resource "cli-ui" do', '  url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"',
                                        '  sha256 "e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35"', "end"]
    file.region(REGION::Install) == ['(libexec/"dev-core").install Dir["*"]']
    file.path.read(encoding: "UTF-8") == REGIONS.sub("  depends_on \"gh\"\n", "  depends_on \"gh\"\n  depends_on \"git\"\n")
    file.dependencies == ["gh", "git"]
  end

  test "a region's blank lines stay blank: no trailing indent is written" do
    Given
    file = formula(REGIONS)

    When
    file.write_region(REGION::Resources, ['resource "a" do', "end", "", 'resource "b" do', "end"])

    Then
    file.path.read(encoding: "UTF-8").include?("  end\n\n  resource \"b\" do\n")
  end

  test "exist? is whether the file is on disk" do
    Expect
    formula.exist?
    !Dev::Deps::FormulaFile.new(path: @dir / "absent.rb").exist?
  end

  test "a region's opening marker spells the region, and every region closes at `# dev:end`: #{marker}" do
    Expect
    region.open_marker == marker
    Dev::Deps::FormulaFile::CLOSE_MARKER == "# dev:end"

    Where
    region            | marker
    REGION::Deps      | "# dev:deps"
    REGION::Resources | "# dev:resources"
    REGION::Install   | "# dev:install"
  end

  test "two specs are equal when url and sha256 are, and print as one line" do
    Given
    a = SPEC.new(url: URI.parse(ASSET), sha256: SHA)
    b = SPEC.new(url: URI.parse(ASSET), sha256: SHA)
    c = SPEC.new(url: URI.parse(ASSET), sha256: "cd" * 32)

    Expect
    a == b
    a.eql?(b)
    a.hash == b.hash
    a != c
    a.to_s == "#{ASSET} (#{SHA})"
  end
end

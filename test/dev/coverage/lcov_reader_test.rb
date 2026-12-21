# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::LcovReaderTest < Minitest::Test
  READER = Dev::Coverage::LcovReader

  # @param root [Pathname]
  # @param text [String] the tracefile's content
  # @return [Pathname] the tracefile
  def tracefile(root, text)
    path = root / "coverage" / "lcov.info"
    path.dirname.mkpath
    path.write(text)
    path
  end

  test "reads SF/DA/end_of_record into file → line → hits, relative paths as simplecov-lcov writes them, every other record passed over" do
    Given "a tracefile with a function record, a branch record and two files"
    root = Pathname(Dir.mktmpdir("lcov-reader-"))
    path = tracefile(root, <<~LCOV)
      TN:
      SF:./lib/dev/x.rb
      FN:3,foo
      FNDA:1,foo
      DA:1,1
      DA:3,0
      DA:4,2,checksum
      BRDA:4,0,0,1
      LF:3
      LH:2
      end_of_record
      SF:lib/dev/y.rb
      DA:2,5
      end_of_record
    LCOV

    When
    report = READER.new.read(path, root:)

    Then "the two files at their root-relative paths, the blank line 2 of x.rb unrecorded"
    report.files == {
      Pathname("lib/dev/x.rb") => { 1 => 1, 3 => 0, 4 => 2 },
      Pathname("lib/dev/y.rb") => { 2 => 5 },
    }
    report.hits(Pathname("lib/dev/x.rb"), 2).nil?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "an absolute SF (llvm-cov's) is relativised against the root, as given or as resolved" do
    Given "a tracefile naming the file by its resolved absolute path, and a root that may be a symlink to it"
    real = Pathname(Dir.mktmpdir("lcov-reader-")).realpath
    link = Pathname(Dir.mktmpdir("lcov-reader-link-")) / "checkout"
    File.symlink(real, link)
    path = tracefile(link, "SF:#{real}/src/main.cpp\nDA:10,1\nend_of_record\n")

    When "reading through the symlinked root"
    report = READER.new.read(path, root: link)

    Then
    report.files == { Pathname("src/main.cpp") => { 10 => 1 } }

    Cleanup
    FileUtils.rm_rf(real)
    FileUtils.rm_rf(link.dirname)
  end

  test "a #{kind} record outside the root is refused: the report was written for another tree" do
    Given
    root = Pathname(Dir.mktmpdir("lcov-reader-"))
    path = tracefile(root, "SF:#{source}\nDA:1,1\nend_of_record\n")

    When
    READER.new.read(path, root:)

    Then
    e = raises READER::RecordOutsideRootError
    e.message.include?("SF:#{source} is outside the repository root #{root}")

    Cleanup
    FileUtils.rm_rf(root)

    Where
    kind        | source
    "absolute"  | "/elsewhere/x"
    "relative"  | "../sibling/x"
  end

  test "the same file recorded twice has its hits summed, as lcov merges tracefiles" do
    Given
    root = Pathname(Dir.mktmpdir("lcov-reader-"))
    path = tracefile(root, "SF:./lib/x.rb\nDA:1,0\nDA:2,1\nend_of_record\nSF:./lib/x.rb\nDA:1,3\nDA:2,0\nend_of_record\n")

    Expect
    READER.new.read(path, root:).files == { Pathname("lib/x.rb") => { 1 => 3, 2 => 1 } }

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a malformed DA record is refused with the tracefile's line: #{record.inspect}" do
    Given
    root = Pathname(Dir.mktmpdir("lcov-reader-"))
    path = tracefile(root, "#{prelude}#{record}\n")

    When
    READER.new.read(path, root:)

    Then
    e = raises READER::MalformedReportError
    e.message.start_with?("#{path}:#{line}:")

    Cleanup
    FileUtils.rm_rf(root)

    Where
    prelude                | record      | line
    ""                     | "DA:1,1"    | 1
    "SF:./lib/x.rb\n"      | "DA:x,1"    | 2
    "SF:./lib/x.rb\n"      | "DA:1"      | 2
    "SF:./lib/x.rb\n"      | "DA:0,1"    | 2
    "SF:./lib/x.rb\n"      | "DA:1,-1"   | 2
  end

  test "an empty tracefile is an empty report" do
    Given
    root = Pathname(Dir.mktmpdir("lcov-reader-"))
    path = tracefile(root, "")

    Expect
    READER.new.read(path, root:) == Dev::Coverage::CoverageReport.new(files: {})

    Cleanup
    FileUtils.rm_rf(root)
  end
end

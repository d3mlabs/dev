# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/disk_usage"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::DiskUsageTest < Minitest::Test
  test "size is what du counts under a directory, in bytes; a directory that is not there is unknown" do
    Given "a directory holding a megabyte"
    dir = Pathname(Dir.mktmpdir("dev-disk-usage-test-"))
    (dir / "blob").binwrite("x" * (1024 * 1024))
    usage = Dev::DiskUsage.new

    When
    size = usage.size(dir)
    missing = usage.size(dir / "nope")

    Then "at least the megabyte (du counts blocks), nothing for the missing one"
    size >= 1024 * 1024
    size < 2 * 1024 * 1024
    missing.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "filesystem is df's answer for the path: a device, bytes used and bytes free" do
    Given
    dir = Pathname(Dir.mktmpdir("dev-disk-usage-test-"))

    When
    filesystem = Dev::DiskUsage.new.filesystem(dir)
    missing = Dev::DiskUsage.new.filesystem(dir / "nope")

    Then
    !filesystem.device.empty?
    filesystem.used_bytes.positive?
    filesystem.free_bytes.positive?
    missing.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a df that does not speak in blocks, and a host without du or df at all, leave both unknown" do
    Given "a PATH whose df prints prose and whose du is nowhere"
    dir = Pathname(Dir.mktmpdir("dev-disk-usage-test-"))
    bin = dir / "bin"
    bin.mkpath
    (bin / "df").write("#!/bin/sh\necho 'Filesystem Size Used Avail'\necho 'disk lots some plenty'\n")
    (bin / "df").chmod(0o755)
    original_path = ENV.fetch("PATH")
    ENV["PATH"] = bin.to_s

    When
    filesystem = Dev::DiskUsage.new.filesystem(dir)
    size = Dev::DiskUsage.new.size(dir)

    Then
    filesystem.nil?
    size.nil?

    Cleanup
    ENV["PATH"] = original_path
    FileUtils.rm_rf(dir)
  end

  test "parse_size reads a du -sk answer — #{why}" do
    Expect
    Dev::DiskUsage.parse_size(out) == bytes

    Where
    out                                   | bytes       | why
    "3072\t/home/runner/actions-runner\n" | 3072 * 1024 | "KiB blocks become bytes"
    "0\t/empty\n"                         | 0           | "an empty tree is zero, not unknown"
    ""                                    | nil         | "an empty capture is unknown"
    "du: cannot read directory\n"         | nil         | "du's error text is unknown"
  end
end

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
end

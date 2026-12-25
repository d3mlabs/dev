# typed: false
# frozen_string_literal: true

require "rbconfig"

# A child process holding a `flock` on a file until released: what a
# test puts in front of a sweep that must keep a lock another process
# holds (dev#1196). The lock is taken before `hold` returns.
class ChildLockHolder
  # @return [Integer] the child's pid
  attr_reader :pid

  # @param path [Pathname, String] the lock file; created when absent
  def initialize(path)
    @path = path.to_s
    @pid = nil
  end

  # Start the child and wait until it holds the lock.
  #
  # @return [self]
  def hold
    reader, writer = IO.pipe
    @pid = spawn(
      RbConfig.ruby, "-e", "f = File.open(ARGV[0], 'w'); f.flock(File::LOCK_EX); puts 'held'; $stdout.flush; sleep", @path,
      out: writer, err: File::NULL,
    )
    writer.close
    raise "the child never took the lock on #{@path}" unless reader.gets&.chomp == "held"

    reader.close
    self
  end

  # End the child, releasing the lock.
  #
  # @return [void]
  def release
    return if @pid.nil?

    Process.kill("TERM", @pid)
    Process.wait(@pid)
    @pid = nil
  end
end

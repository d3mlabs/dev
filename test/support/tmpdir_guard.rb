# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"

# Every temp dir of a test run under one scratch dir of the process.
# `arm` makes the scratch dir and points `TMPDIR` at it before the first
# `Dir.mktmpdir`, so `Dir.tmpdir` answers it for every test and every
# child a test spawns. After each test the guard reads the scratch dir:
# an entry the test left fails that test by name and is removed, so the
# next test is never blamed for it. `Minitest.after_run` removes the
# scratch dir whole.
#
# A test removes what it makes in its `Cleanup` block, or in `teardown`
# for what `setup` made. An entry the whole run keeps — the process's
# data root — is declared with `keep`.
module TmpdirGuard
  TMPDIR_ENV = "TMPDIR"

  class << self
    # @return [Pathname, nil] the process's scratch dir, once armed
    attr_reader :scratch

    # Make the scratch dir and point `TMPDIR` at it.
    #
    # @return [Pathname] the scratch dir
    def arm
      @scratch = Pathname(Dir.mktmpdir("dev-test-"))
      @kept = []
      ENV[TMPDIR_ENV] = @scratch.to_s
      Minitest.after_run { FileUtils.rm_rf(@scratch) }
      @scratch
    end

    # Declare an entry of the scratch dir the whole run keeps.
    #
    # @param path [String, Pathname]
    # @return [void]
    def keep(path)
      @kept << Pathname(path).basename.to_s
      nil
    end

    # @return [Array<Pathname>] what the scratch dir holds beyond the kept entries
    def leaked
      scratch.children.reject { |entry| @kept.include?(entry.basename.to_s) }.sort
    end
  end

  # After the test's own teardown: what it left in the scratch dir is
  # removed and named as the test's failure.
  #
  # @return [void]
  def after_teardown
    super
    leaked = TmpdirGuard.leaked
    return if leaked.empty?

    leaked.each { |entry| FileUtils.rm_rf(entry) }
    names = leaked.map { |entry| entry.basename.to_s }.join(", ")
    flunk("left #{leaked.size} #{leaked.size == 1 ? "entry" : "entries"} in TMPDIR — remove what the test makes in its Cleanup: #{names}")
  end
end

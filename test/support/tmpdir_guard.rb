# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"

# The suite's temp dirs under one scratch root per process (dev#1271):
# `arm` makes the scratch dir under the machine's tmpdir and points
# `TMPDIR` at it before any `Dir.mktmpdir`, so every temp dir a test —
# or a child it spawns — makes lands there, in a directory of a few
# entries rather than the machine's of hundreds of thousands. After
# every test the guard looks at the scratch dir: an entry a test left
# fails that test by name and is removed, so the next test is never
# blamed for it. `Minitest.after_run` removes the scratch dir whole.
#
# A test removes what it makes in its `Cleanup` block (or `teardown`);
# an entry the whole run keeps — the process's data root — is declared
# with `keep`. The scratch dir is the process's today; a per-test
# scratch dir is `arm` called per test, nothing else.
module TmpdirGuard
  # The variable `Dir.tmpdir` reads first.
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
    # @param path [String, Pathname] the entry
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
    flunk("left #{leaked.size} #{leaked.size == 1 ? "entry" : "entries"} in TMPDIR — remove it in Cleanup: #{leaked.map { |entry| entry.basename.to_s }.join(", ")}")
  end
end

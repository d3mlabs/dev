# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/install_stamp"
require "dev/deps/lockfile_service"
require "dev/deps/lockfile"
require "dev/deps/dependency"
require "tmpdir"
require "fileutils"

transform!(RSpock::AST::Transformation)
class Dev::Deps::InstallStampTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("dev-install-stamp-test-")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  # A project dir with a lock.
  def build_locked_project(name = "project")
    project = File.join(@dir, name)
    FileUtils.mkdir_p(project)
    write_lock(project, version: "1.90.0")
    project
  end

  def write_lock(project, version:)
    Dev::Deps::LockfileService.new(dir: project).write(Dev::Deps::Lockfile.new(
      [Dev::Deps::Dependency.new(name: "boost", integration: :cmake, group: :app, version:, hash: nil, metadata: {})],
    ))
  end

  def build_stamp(project)
    Dev::Deps::InstallStamp.new(project_root: project, state_dir: File.join(@dir, "state"))
  end

  test "a recorded install of the lock as it is now is current" do
    Given
    stamp = build_stamp(build_locked_project)

    When
    stamp.record!

    Then
    stamp.recorded?
    stamp.current?
  end

  test "a retired build-deps.lock is not part of what an install consumed" do
    Given "a recorded project that then gains a stray build-deps.lock"
    project = build_locked_project
    stamp = build_stamp(project)
    stamp.record!
    File.write(File.join(project, "build-deps.lock"), "brew:\n  cmake: { group: build, version: '3.31' }\n")

    Expect "the install digest does not move: the file is LockfileService#read's to refuse, not a lock input"
    stamp.current?
  end

  test "a lock change after the last install is not current" do
    Given "a recorded project whose lock then changes (e.g. git pull)"
    project = build_locked_project
    stamp = build_stamp(project)
    stamp.record!
    write_lock(project, version: "1.91.0")

    Expect
    stamp.recorded?
    !stamp.current?
  end

  # dev's own Gemfile.lock shape: the project's gem under `remote: .`, its
  # version `VERSION`'s mirror, and a locked gem beside it.
  GEMFILE_LOCK = <<~LOCK
    PATH
      remote: .
      specs:
        dev (0.8.0)
          cli-ui (~> 2.0)

    GEM
      remote: https://rubygems.org/
      specs:
        cli-ui (2.7.0)

    CHECKSUMS
      cli-ui (2.7.0) sha256=e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35
      dev (0.8.0)
  LOCK

  test "a release bump of the project's own gem in Gemfile.lock is not an install change: a path gem is pointed at, never installed from the lock (dev#527)" do
    Given "a recorded project that is a gem of itself, then released"
    project = build_locked_project
    File.write(File.join(project, "Gemfile.lock"), GEMFILE_LOCK)
    stamp = build_stamp(project)
    stamp.record!
    File.write(File.join(project, "Gemfile.lock"), GEMFILE_LOCK.gsub("dev (0.8.0)", "dev (0.8.1)"))

    Expect
    stamp.current?
  end

  test "a change to any other line of Gemfile.lock after the last install is an install change, as before" do
    Given "a recorded project whose lock then moves a gem it installs"
    project = build_locked_project
    File.write(File.join(project, "Gemfile.lock"), GEMFILE_LOCK)
    stamp = build_stamp(project)
    stamp.record!
    File.write(File.join(project, "Gemfile.lock"), GEMFILE_LOCK.gsub("cli-ui (2.7.0)", "cli-ui (2.8.0)"))

    Expect
    !stamp.current?
  end

  test "a never-installed project is recorded nowhere and not current" do
    Given "a lock but no stamp on this machine"
    stamp = build_stamp(build_locked_project)

    Expect
    !stamp.recorded?
    !stamp.current?
  end

  test "a project with no lockfiles has nothing to install: current, and record! writes no stamp" do
    Given "an empty project"
    project = File.join(@dir, "project")
    FileUtils.mkdir_p(project)
    stamp = build_stamp(project)

    When "recording"
    stamp.record!

    Then
    stamp.current?
    !stamp.recorded?
    !stamp.path.exist?
  end

  test "the stamp records the checkout it is for, so an orphan can be told from a live one (dev#529)" do
    Given
    project = build_locked_project
    stamp = build_stamp(project)

    When
    stamp.record!

    Then
    (stamp.path.dirname + "checkout").read == File.expand_path(project)
  end

  test "prune_orphans! removes the stamps of checkouts that are gone and legacy stamps that name none; a live stamp and a non-stamp entry stay (dev#529)" do
    Given "four entries in the state dir"
    state = File.join(@dir, "state")
    live_stamp = build_stamp(build_locked_project)
    live_stamp.record!
    gone = File.join(@dir, "gone")
    FileUtils.mkdir_p(gone)
    File.write(File.join(gone, "Gemfile.lock"), "GEM\n  specs:\n")
    gone_stamp = build_stamp(gone)
    gone_stamp.record!
    FileUtils.rm_rf(gone)
    legacy = File.join(state, "old-checkout-0badf00d")
    FileUtils.mkdir_p(legacy)
    File.write(File.join(legacy, "installed-digest"), "a" * 64)
    other = File.join(state, "not-a-stamp")
    FileUtils.mkdir_p(other)
    File.write(File.join(other, "something.md"), "x")

    When
    pruned = live_stamp.prune_orphans!

    Then
    pruned.sort == [gone_stamp.path.dirname, Pathname(legacy)].sort
    Dir.children(state).sort == [live_stamp.path.dirname.basename.to_s, "not-a-stamp"].sort
    live_stamp.current?
  end

  test "prune_orphans! with no state dir yet is nothing pruned" do
    Expect
    build_stamp(build_locked_project).prune_orphans! == []
  end

  test "two checkouts of one project keep independent stamps" do
    Given "the same project content at two paths"
    project_a = build_locked_project
    project_b = File.join(@dir, "elsewhere", "project")
    FileUtils.mkdir_p(File.dirname(project_b))
    FileUtils.cp_r(project_a, project_b)
    stamp_a = build_stamp(project_a)
    stamp_b = build_stamp(project_b)

    When "installing only checkout A"
    stamp_a.record!

    Then "checkout B is still not current"
    stamp_a.current?
    !stamp_b.current?
    !stamp_b.recorded?
  end
end

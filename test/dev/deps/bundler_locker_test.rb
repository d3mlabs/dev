# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps"
require "dev/deps/bundler_locker"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/shadowenv_exec"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::BundlerLockerTest < Minitest::Test
  def bundler_declarations(&block)
    Dev::Deps.define(&block).declarations.select { |d| d.integration == :bundler }
  end

  # A locker whose bundler boundary is the fake seam: the test owns what
  # `shadowenv exec -- bundle lock` answers, and can assert what it was sent.
  def build_locker(dir, shadowenv_exec)
    Dev::Deps::BundlerLocker.new(project_root: dir, shadowenv_exec: shadowenv_exec)
  end

  # The lock as it stands when the locker runs: a Ruby pinned, or none.
  def lockfile(ruby_version: nil)
    return Dev::Deps::Lockfile::EMPTY if ruby_version.nil?

    Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :app, version: ruby_version, hash: nil, metadata: {}),
    ])
  end

  # Every gem floating: the bare verb's shape.
  def all(declarations)
    declarations.map(&:name)
  end

  def succeeded
    ["", "", exit_status(0)]
  end

  # The env every bundle lock runs under: the generated Gemfile.
  #
  # @param dir [String] the project root
  # @return [Hash{String => String}]
  def gemfile_env(dir)
    { "BUNDLE_GEMFILE" => (Pathname(dir) / "Gemfile").to_s }
  end

  test "lock generates a Gemfile mapping dev groups to bundler groups" do
    Given "gem declarations in the default and test groups"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)
    decls = bundler_declarations do
      gem "ffi", "^1.17"
      group :test do
        gem "minitest", "~5.0", require: false
      end
    end

    When "locking the declaration set, the lock pinning Ruby 4.0.9"
    locker.lock(decls, floating: all(decls), lockfile: lockfile(ruby_version: "4.0.9"))
    gemfile = (Pathname(dir) / "Gemfile").read

    Then "the Gemfile names the verb that regenerates it, and pins the source, the locked ruby, default gem, and grouped gem with options — ranges in bundler's grammar"
    _ * shadowenv_exec.capture3 >> succeeded
    gemfile.include?("run `dev deps update`")
    gemfile.include?(%(source "https://rubygems.org"))
    gemfile.include?(%(ruby "4.0.9"))
    gemfile.include?(%(gem "ffi", ">= 1.17.0", "< 2.0.0"))
    gemfile.include?("group :test do")
    gemfile.include?(%(  gem "minitest", ">= 5.0.0", "< 5.1.0", require: false))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "lock runs bundle lock through the project's shadowenv, against the generated Gemfile, floating every gem when every gem floats" do
    Given "a locker over the spawn seam, and a lock pinning no Ruby"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)
    decls = bundler_declarations { gem "ffi" }

    When "locking with every gem floating — the bare verb's shape"
    locker.lock(decls, floating: all(decls), lockfile: lockfile)

    Then "bundle lock --update was sent to the seam, not spawned bare; the Gemfile names no ruby"
    1 * shadowenv_exec.capture3("bundle", "lock", "--update", env: gemfile_env(dir)) >> succeeded
    !(Pathname(dir) / "Gemfile").read.include?("ruby ")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "lock floats the named gems through bundler's own unlock, ignoring names from other channels" do
    Given "a locker over the spawn seam, two gems declared, one of them and a brew formula named"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)
    decls = bundler_declarations do
      gem "ffi"
      gem "rake"
    end

    When "dev deps update rake cmake"
    locker.lock(decls, floating: ["rake", "cmake"], lockfile: lockfile)

    Then "bundle lock --update rake was sent"
    1 * shadowenv_exec.capture3("bundle", "lock", "--update", "rake", env: gemfile_env(dir)) >> succeeded

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "lock keeps bundle lock conservative when no gem is named" do
    Given "a subset re-lock naming only a brew formula"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)

    When "dev deps update cmake"
    locker.lock(bundler_declarations { gem "ffi" }, floating: ["cmake"], lockfile: lockfile)

    Then "plain bundle lock: Gemfile.lock keeps every gem that still satisfies the Gemfile"
    1 * shadowenv_exec.capture3("bundle", "lock", env: gemfile_env(dir)) >> succeeded

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "lock floats every gem, as --update alone, when every gem is named: bundler's whole-set update, transitives included" do
    Given "a locker over the spawn seam, two gems declared and both named"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)
    decls = bundler_declarations do
      gem "ffi"
      gem "rake"
    end

    When "dev deps update ffi rake"
    locker.lock(decls, floating: ["rake", "ffi"], lockfile: lockfile)

    Then "bundle lock --update was sent"
    1 * shadowenv_exec.capture3("bundle", "lock", "--update", env: gemfile_env(dir)) >> succeeded

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "lock is a no-op for an empty declaration set" do
    Given "no bundler declarations"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)

    When "locking"
    locker.lock([], floating: [], lockfile: lockfile)

    Then "no Gemfile is written"
    0 * shadowenv_exec.capture3
    !(Pathname(dir) / "Gemfile").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "lock raises LockError when bundle lock fails" do
    Given "a bundle lock that will fail"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)

    When "locking"
    locker.lock(bundler_declarations { gem "ffi" }, floating: ["ffi"], lockfile: lockfile)

    Then
    _ * shadowenv_exec.capture3 >> ["", "could not resolve", exit_status(1)]
    raises Dev::Deps::BundlerLocker::LockError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the seam defaults to the project's own shadowenv" do
    Given "a project root, and a seam for the constructor to answer with"
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    seam = Dev::Deps::ShadowenvExec.new(project_root: dir)

    When "constructing without an explicit seam"
    Dev::Deps::BundlerLocker.new(project_root: dir)

    Then "the default seam was built over the project root"
    1 * Dev::Deps::ShadowenvExec.new(project_root: Pathname(dir)) >> seam

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

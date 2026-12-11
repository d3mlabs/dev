# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps"
require "dev/deps/bundler_locker"
require "dev/deps/dependency"
require "dev/deps/gem_target"
require "dev/deps/gemspec_seeds"
require "dev/deps/lockfile"
require "dev/lifecycle/file_selection"
require "dev/lifecycle/packager_spec"
require "dev/deps/shadowenv_exec"
require "dev/deps/toolchain_exec"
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

  # What `bundle --version` answers.
  def bundler(version = "2.7.2")
    ["Bundler version #{version}", "", exit_status(0)]
  end

  NO_SEEDS = Dev::Deps::GemspecSeeds.new

  # A gem target: +name+ at +root+, its runtime rows in +groups+.
  def gem_target(name, root: ".", groups: [:runtime], target: name, desc: "The #{name} gem")
    Dev::Deps::GemTarget.new(
      spec: Dev::Lifecycle::PackagerSpec::Rubygem.new(name:, root:), target:, summary: desc, groups:,
    )
  end

  # A locker in gem mode: the project ships +gem_targets+; the seeds are the test's.
  def gem_locker(dir, shadowenv_exec, gem_targets, seeds: NO_SEEDS)
    Dev::Deps::BundlerLocker.new(project_root: dir, shadowenv_exec:, gem_targets:, seeds: -> { seeds })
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
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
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
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", "--update", "--add-checksums", env: gemfile_env(dir)) >> succeeded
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
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", "--update", "rake", "--add-checksums", env: gemfile_env(dir)) >> succeeded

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

    Then "plain bundle lock, checksums asked for: Gemfile.lock keeps every gem that still satisfies the Gemfile"
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", "--add-checksums", env: gemfile_env(dir)) >> succeeded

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
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", "--update", "--add-checksums", env: gemfile_env(dir)) >> succeeded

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
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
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

  test "a bundler older than 2.5 is refused by name before anything is written: it has no --add-checksums" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = build_locker(dir, shadowenv_exec)

    When
    locker.lock(bundler_declarations { gem "ffi" }, floating: ["ffi"], lockfile: lockfile)

    Then
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler("2.4.22")
    0 * shadowenv_exec.capture3("bundle", "lock", "--update", "--add-checksums", env: gemfile_env(dir))
    e = raises Dev::Deps::BundlerLocker::BundlerTooOldError
    e.message == "bundler 2.4.22 is too old: the lock's CHECKSUMS need bundler 2.5 or newer (`bundle lock --add-checksums`)"
    !(Pathname(dir) / "Gemfile").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A seam answering bundler's version and remembering what the gemspec
  # held when `bundle lock` ran: the order of the two writes is the point.
  class GemModeExec
    include Dev::Deps::ToolchainExec
    include ExitStatuses

    attr_reader :calls, :gemspec_when_locked

    def initialize(gemspec)
      @gemspec = gemspec
      @calls = []
    end

    def capture3(*command, env: {})
      @calls << [command, env]
      return ["Bundler version 2.7.2", "", exit_status(0)] if command == ["bundle", "--version"]

      @gemspec_when_locked = @gemspec.read if @gemspec.exist?
      ["", "", exit_status(0)]
    end
  end

  test "gem mode: a project with a gem target gets its gemspec written before the lock, and a Gemfile selecting the gem by its target's group, no ruby directive, the gem's own rows left to the gemspec" do
    Given "a gem target over the runtime group, a test group beside it, and no gemspec yet"
    dir = Pathname(Dir.mktmpdir("dev-bundler-locker-test-"))
    exec = GemModeExec.new(dir / "rspock.gemspec")
    locker = gem_locker(dir, exec, [gem_target("rspock", target: "rspock")])
    decls = bundler_declarations do
      group :runtime do
        gem "zeitwerk", "~2.6"
      end
      group :test do
        gem "minitest", "^5.0", require: false
      end
    end

    When
    locker.lock(decls, floating: all(decls), lockfile: lockfile(ruby_version: "4.0.6"))

    Then
    exec.calls == [
      [["bundle", "--version"], {}],
      [["bundle", "lock", "--update", "--add-checksums"], gemfile_env(dir)],
    ]
    (dir / "Gemfile").read == <<~GEMFILE
      # Generated by dev from dependencies.rb. Do not edit.
      # Add or change gems in dependencies.rb and run `dev deps update`.

      source "https://rubygems.org"

      group :rspock do
        gem "rspock", path: "."
      end

      group :test do
        gem "minitest", ">= 5.0.0", "< 6.0.0", require: false
      end
    GEMFILE
    exec.gemspec_when_locked.include?(%(s.add_dependency "zeitwerk", ">= 2.6.0", "< 2.7.0"))
    exec.gemspec_when_locked.include?(%(s.required_ruby_version = ">= 4.0"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gem mode: two gems at the root and one nested each get a line, a dashed target's group quoted, a nested root as the path" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    gems = [
      gem_target("rspock", groups: [:runtime]),
      gem_target("ast_transform", target: "ast-transform", groups: [:runtime]),
      gem_target("b", root: "gems/b", groups: [:b]),
    ]
    locker = gem_locker(dir, shadowenv_exec, gems)

    When
    locker.lock([], floating: [], lockfile: lockfile)

    Then
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", "--add-checksums", env: gemfile_env(dir)) >> succeeded
    (Pathname(dir) / "Gemfile").read.lines(chomp: true).drop(3) == [
      %(source "https://rubygems.org"),
      "",
      "group :rspock do",
      %(  gem "rspock", path: "."),
      "end",
      "",
      %(group :"ast-transform" do),
      %(  gem "ast_transform", path: "."),
      "end",
      "",
      "group :b do",
      %(  gem "b", path: "gems/b"),
      "end",
    ]
    (Pathname(dir) / "rspock.gemspec").file?
    (Pathname(dir) / "ast_transform.gemspec").file?
    (Pathname(dir) / "gems/b/b.gemspec").read.include?(%(File.expand_path("../../VERSION", __dir__)))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  MARKED_GEMSPEC = "Gem::Specification.new do |s|\n  s.version = X::VERSION\n  # dev:dependencies\n  # dev:end\n  # dev:files\n  s.files = []\n  # dev:end\nend\n"
  UNMARKED_GEMSPEC = "Gem::Specification.new do |s|\n  s.version = X::VERSION\nend\n"
  # The files region as dev renders it for the whole root.
  FILES_REGION = <<~RUBY.gsub(/^/, "  ")
    rules = []
    s.files = Dir.glob("**/*", File::FNM_DOTMATCH, base: __dir__).select do |path|
      File.file?(File.join(__dir__, path)) &&
        rules.reduce(true) { |kept, (glob, keep)| File.fnmatch?(glob, path, File::FNM_PATHNAME | File::FNM_DOTMATCH) ? keep : kept }
    end.sort
  RUBY

  test "gem mode: a gemspec on disk has its regions rewritten and nothing else" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = gem_locker(dir, shadowenv_exec, [gem_target("rspock")])
    (Pathname(dir) / "rspock.gemspec").write(MARKED_GEMSPEC)
    decls = bundler_declarations { group(:runtime) { gem "zeitwerk" } }

    When
    locker.lock(decls, floating: [], lockfile: lockfile)

    Then
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", "--add-checksums", env: gemfile_env(dir)) >> succeeded
    (Pathname(dir) / "rspock.gemspec").read == <<~RUBY
      Gem::Specification.new do |s|
        s.version = X::VERSION
        # dev:dependencies
        s.add_dependency "zeitwerk"
        # dev:end
        # dev:files
        rules = []
        s.files = Dir.glob("**/*", File::FNM_DOTMATCH, base: __dir__).select do |path|
          File.file?(File.join(__dir__, path)) &&
            rules.reduce(true) { |kept, (glob, keep)| File.fnmatch?(glob, path, File::FNM_PATHNAME | File::FNM_DOTMATCH) ? keep : kept }
        end.sort
        # dev:end
      end
    RUBY

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gem mode: a gemspec on disk without the markers refuses the lock before bundler runs, the file untouched" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = gem_locker(dir, shadowenv_exec, [gem_target("rspock")])
    (Pathname(dir) / "rspock.gemspec").write(UNMARKED_GEMSPEC)

    When
    locker.lock([], floating: [], lockfile: lockfile)

    Then
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    0 * shadowenv_exec.capture3("bundle", "lock", "--add-checksums", env: gemfile_env(dir))
    raises Dev::Deps::GemspecRender::MissingMarkersError
    (Pathname(dir) / "rspock.gemspec").read == UNMARKED_GEMSPEC
    !(Pathname(dir) / "Gemfile").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "gem mode: a floating gem the Gemfile leaves to a gemspec moves bundler's whole set — bundler unlocks by Gemfile name: #{what}" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = gem_locker(dir, shadowenv_exec, [gem_target("rspock", groups: [:runtime])])
    decls = bundler_declarations do
      group(:runtime) { gem "zeitwerk" }
      group(:test) { gem "minitest" }
      group(:test) { gem "rake" }
    end

    When
    locker.lock(decls, floating:, lockfile: lockfile)

    Then
    1 * shadowenv_exec.capture3("bundle", "--version") >> bundler
    1 * shadowenv_exec.capture3("bundle", "lock", *args, "--add-checksums", env: gemfile_env(dir)) >> succeeded

    Where
    what                          | floating                | args
    "the gemspec's row"           | ["zeitwerk"]            | ["--update"]
    "one Gemfile row"             | ["minitest"]            | ["--update", "minitest"]
    "every Gemfile row"           | ["minitest", "rake"]    | ["--update"]
    "nothing of bundler's"        | ["cmake"]               | []
  end

  test "stale names each gem target's gemspec that dev deps update would write differently — absent, regions out of step, or without the markers — and none in step: #{what}" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    shadowenv_exec = Dev::Deps::ShadowenvExec.new(project_root: dir)
    locker = gem_locker(dir, shadowenv_exec, [gem_target("rspock"), gem_target("b", root: "gems/b", groups: [:b])])
    decls = bundler_declarations { group(:runtime) { gem "zeitwerk" } }
    (Pathname(dir) / "gems/b").mkpath
    (Pathname(dir) / "gems/b/b.gemspec").write(MARKED_GEMSPEC.sub("s.files = []\n", ""))
    (Pathname(dir) / "rspock.gemspec").write(rspock) if rspock

    When
    stale = locker.stale(decls)

    Then
    0 * shadowenv_exec.capture3
    stale == expected

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    what                     | rspock                                                                       | expected
    "absent"                 | nil                                                                          | ["rspock.gemspec", "gems/b/b.gemspec"]
    "regions behind"         | MARKED_GEMSPEC                                                               | ["rspock.gemspec", "gems/b/b.gemspec"]
    "no markers"             | UNMARKED_GEMSPEC                                                             | ["rspock.gemspec", "gems/b/b.gemspec"]
    "in step"                | MARKED_GEMSPEC.sub("# dev:dependencies\n", "# dev:dependencies\n  s.add_dependency \"zeitwerk\"\n").sub("  s.files = []\n", FILES_REGION) | ["gems/b/b.gemspec"]
  end

  test "stale is nothing outside gem mode: the Gemfile is the lock's own, not a file the author shares" do
    Given
    dir = Dir.mktmpdir("dev-bundler-locker-test-")
    locker = build_locker(dir, Dev::Deps::ShadowenvExec.new(project_root: dir))

    Expect
    locker.stale(bundler_declarations { gem "ffi" }) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

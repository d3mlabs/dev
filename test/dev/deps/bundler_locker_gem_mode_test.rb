# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/bundler_locker"
require "dev/deps/gem_target"
require "dev/deps/gemspec_seeds"
require "dev/deps/lockfile"
require "dev/deps/toolchain_exec"
require "dev/lifecycle/packager_spec"
require "bundler"
require "open3"
require "tmpdir"

# Gem mode against the real bundler (dev#941): what the locker writes is
# a Gemfile bundler reads the way dev means it. Path gems only, so no
# network: bundler resolves them without fetching an index.
transform!(RSpock::AST::Transformation)
class Dev::Deps::BundlerLockerGemModeTest < Minitest::Test
  # The test's own bundler, outside the test's own bundle.
  class HostExec
    include Dev::Deps::ToolchainExec

    def initialize(dir)
      @dir = dir
    end

    def capture3(*command, env: {})
      Bundler.with_unbundled_env { Open3.capture3(env, *command, chdir: @dir.to_s) }
    end
  end

  SEEDS = Dev::Deps::GemspecSeeds.new(authors: ["dev"], email: ["dev@example.com"])

  def setup
    @dir = Pathname(Dir.mktmpdir("dev-gem-mode-"))
    (@dir / "VERSION").write("0.1.0\n")
    @exec = HostExec.new(@dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def gem_target(name, root: ".", target: name)
    Dev::Deps::GemTarget.new(
      spec: Dev::Lifecycle::PackagerSpec::Rubygem.new(name:, root:), target:, summary: "The #{name} gem", groups: [],
    )
  end

  def lock(*gems)
    gems.each { |gem| (@dir / gem.root / "lib").mkpath }
    Dev::Deps::BundlerLocker.new(project_root: @dir, shadowenv_exec: @exec, gem_targets: gems, seeds: -> { SEEDS })
      .lock([], floating: [], lockfile: Dev::Deps::Lockfile::EMPTY)
  end

  # The gems `bundle exec` activates with +without+ left out.
  def activated(without:)
    out, err, status = @exec.capture3(
      "bundle", "exec", "ruby", "-e", "puts Gem.loaded_specs.keys.sort.join(' ')",
      env: { "BUNDLE_GEMFILE" => (@dir / "Gemfile").to_s, "BUNDLE_WITHOUT" => without },
    )
    raise err unless status.success?

    out.split - ["bundler"]
  end

  test "one gem at the root: the lock carries the gem under PATH remote: . with CHECKSUMS, and the gem selects as its target's group" do
    When
    lock(gem_target("rspock", target: "rspock"))
    lock_text = (@dir / "Gemfile.lock").read

    Then "the gemspec dev authored is the one bundler read"
    lock_text.include?("PATH\n  remote: .\n  specs:\n    rspock (0.1.0)\n")
    lock_text.include?("CHECKSUMS\n")
    activated(without: "").include?("rspock")
    !activated(without: "rspock").include?("rspock")
  end

  test "a `gemspec` line in a group block does not select as that group — why the locker writes `gem … path:` instead" do
    Given "a Gemfile bundler's own idiom would suggest"
    (@dir / "lib").mkpath
    (@dir / "rspock.gemspec").write(<<~RUBY)
      Gem::Specification.new do |s|
        s.name = "rspock"
        s.version = "0.1.0"
        s.summary = "x"
        s.authors = ["dev"]
        s.files = []
      end
    RUBY
    (@dir / "Gemfile").write(%(source "https://rubygems.org"\n\ngroup :rspock do\n  gemspec name: "rspock"\nend\n))

    When
    _out, err, status = @exec.capture3("bundle", "lock", env: { "BUNDLE_GEMFILE" => (@dir / "Gemfile").to_s })

    Then
    status.success? || raise(err)
    activated(without: "rspock").include?("rspock")
  end

  test "two gems at the root and one nested: one PATH block for the root, one for the nested root, each gem in its own group" do
    When
    lock(gem_target("rspock"), gem_target("ast_transform", target: "ast-transform"), gem_target("b", root: "gems/b"))
    lock_text = (@dir / "Gemfile.lock").read

    Then
    lock_text.include?("PATH\n  remote: .\n  specs:\n    ast_transform (0.1.0)\n    rspock (0.1.0)\n")
    lock_text.include?("PATH\n  remote: gems/b\n  specs:\n    b (0.1.0)\n")
    activated(without: "") == ["ast_transform", "b", "rspock"]
    activated(without: "ast-transform") == ["b", "rspock"]
    activated(without: "b") == ["ast_transform", "rspock"]
  end

  test "the authored gemspec builds without dev: `gem build` in the gem's root over the files region" do
    Given
    lock(gem_target("rspock"))
    (@dir / "lib/rspock.rb").write("module Rspock; end\n")

    When
    out, err, status = @exec.capture3("gem", "build", "rspock.gemspec", "--output", (@dir / "rspock.gem").to_s)
    contents, _err, _status = @exec.capture3("sh", "-c", "tar -xOf rspock.gem data.tar.gz | tar -tzf -")

    Then
    status.success? || raise("#{out}\n#{err}")
    contents.split.sort == %w[Gemfile Gemfile.lock VERSION lib/rspock.rb rspock.gemspec]
  end
end

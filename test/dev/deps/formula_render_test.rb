# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/formula_render"
require "dev/lifecycle/manifest"
require "fileutils"
require "pathname"
require "tmpdir"

# What `dev deploy brew` writes into a formula's regions, from the build's
# release entry (what it installs) and its archive (what it ships).
transform!(RSpock::AST::Transformation)
class Dev::Deps::FormulaRenderTest < Minitest::Test
  EXPORT = Dev::Lifecycle::Manifest::Release::Export
  ADDRESS = Dev::Deps::PackageAddress
  TAP = Dev::Deps::TapName

  def pin(integration, name, version: "1.0", tap: nil, digest: nil, metadata: {})
    coordinate = tap && TAP.new(name: tap)
    EXPORT.new(address: ADDRESS.new(integration:, name:, coordinate:), version:, targets: [], digest:, metadata:)
  end

  def hosts(*oses)
    { "environments" => { "host" => oses.map(&:to_s) } }
  end

  def render
    Dev::Deps::FormulaRender.new
  end

  test "depends_on lines come from the formula pins the build installs — brew formulae and the interpreters, each named as brew resolves it — universal ones first, then a host's in its block" do
    Given "dev-core's runtime: core formulae everywhere, the container engine on macOS, zip on Linux, a tap's ruby, a versioned core python"
    deps = [
      pin(:brew, "gh"),
      pin(:brew, "colima", metadata: hosts(:darwin)),
      pin(:brew, "git"),
      pin(:brew, "unzip", metadata: hosts(:linux)),
      pin(:brew, "docker", metadata: hosts(:darwin)),
      pin(:ruby, "ruby", version: "4.0.6", tap: "d3mlabs/d3mlabs", metadata: { "tap" => "d3mlabs/d3mlabs", "version_suffix" => "4.0.6" }),
      pin(:python, "python@3.12", version: "3.12.4", metadata: { "version_suffix" => "3.12" }),
      pin(:brew, "wwise-cli", tap: "d3mlabs/d3mlabs", metadata: { "tap" => "d3mlabs/d3mlabs" }),
      pin(:brew, "jq", tap: "homebrew/core", metadata: { "tap" => "homebrew/core" }),
    ]

    Expect
    render.deps("dev-core", deps) == [
      "# rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten",
      'depends_on "gh"',
      'depends_on "git"',
      'depends_on "d3mlabs/d3mlabs/ruby@4.0.6"',
      'depends_on "python@3.12"',
      'depends_on "d3mlabs/d3mlabs/wwise-cli"',
      'depends_on "jq"',
      "",
      "on_macos do",
      '  depends_on "colima"',
      '  depends_on "docker"',
      "end",
      "",
      "on_linux do",
      '  depends_on "unzip"',
      "end",
    ]
  end

  test "a pin held on both hosts is universal; one held only in an image is no edge — a destination installs on a host; the other integrations' pins are not brew's to install" do
    Given
    deps = [
      pin(:brew, "shadowenv", metadata: hosts(:darwin, :linux)),
      pin(:brew, "winbind", metadata: { "environments" => { "image" => ["snappy-linux"] } }),
      pin(:gh, "ai-flow", version: "v1.1.5"),
      pin(:bundler, "cli-ui", version: "2.7.0"),
    ]

    Expect
    render.deps("dev-core", deps) == [
      "# rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten",
      'depends_on "shadowenv"',
    ]
  end

  test "resource blocks come from the gems the build installs: rubygems' download url and the lock's checksum as a bare hex sha256, a blank line between" do
    Given
    deps = [
      pin(:bundler, "cli-ui", version: "2.7.0", digest: "SHA256=e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35"),
      pin(:brew, "gh"),
      pin(:bundler, "sorbet-runtime", version: "0.6.13295", digest: "sha256=c61a89c1a2c6ed79b4d38c64b9ce2c03de4d362e6803be2a871562000964114e"),
    ]

    Expect
    render.resources("dev-core", deps) == [
      "# rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten",
      'resource "cli-ui" do',
      '  url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"',
      '  sha256 "e36147f2e8088796b996f0560f577bd1599f2b6aa3c374fe09fff59af5589c35"',
      "end",
      "",
      'resource "sorbet-runtime" do',
      '  url "https://rubygems.org/downloads/sorbet-runtime-0.6.13295.gem"',
      '  sha256 "c61a89c1a2c6ed79b4d38c64b9ce2c03de4d362e6803be2a871562000964114e"',
      "end",
    ]
  end

  test "a gem the lock holds without a checksum cannot be vendored: refused naming the gem and the remedy" do
    When
    render.resources("dev-core", [pin(:bundler, "cli-ui", version: "2.7.0")])

    Then
    error = raises(Dev::Deps::FormulaRender::MissingGemDigestError)
    error.message.include?("cli-ui 2.7.0")
    error.message.include?("dev deps update")
  end

  test "the install region: the tree whole into libexec/<target>, the carried pins' sidecar when any, the gems vendored when any, one symlink per bin/ executable" do
    Given
    tree = Pathname(Dir.mktmpdir("formula-render-"))
    (tree / "bin").mkpath
    (tree / "bin" / "dev").write("#!/bin/sh")
    (tree / "bin" / "dev-helper").write("#!/bin/sh")
    (tree / "bin" / "notes").mkpath
    (tree / "lib").mkpath
    carries = Dev::Lifecycle::Manifest::Release::CarriedExports.new({ xcode: [pin(:brew, "xcodes", version: "2.2.1")] })
    gem = pin(:bundler, "cli-ui", version: "2.7.0", digest: "SHA256=ab")

    When
    lines = render.install("dev-core", tree, carries:, deps: [gem])
    bare = render.install("dev-core", tree, carries: Dev::Lifecycle::Manifest::Release::CarriedExports.none, deps: [])

    Then
    lines == [
      "# rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten",
      '(libexec/"dev-core").install Dir["*"]',
      "(libexec/\"dev-core/carried-exports.json\").write <<~'JSON'",
      *carries.render.chomp.lines(chomp: true).map { |line| "  #{line}" },
      "JSON",
      'ENV["GEM_HOME"] = libexec',
      'ENV["GEM_PATH"] = libexec',
      "resources.each { |r| system \"gem\", \"install\", r.cached_download, \"--no-document\", \"--ignore-dependencies\", \"--install-dir\", libexec }",
      'bin.install_symlink libexec/"dev-core/bin/dev", libexec/"dev-core/bin/dev-helper"',
    ]
    bare == [
      "# rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten",
      '(libexec/"dev-core").install Dir["*"]',
      'bin.install_symlink libexec/"dev-core/bin/dev", libexec/"dev-core/bin/dev-helper"',
    ]

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a build pinning its Ruby runs on it at the destination: the install region writes `ruby` beside the tree — a symlink to the keg's — and vendors the gems with that keg's `gem`, never PATH's (dev#938)" do
    Given "a tree, a Ruby pin from the tap, and a gem"
    tree = Pathname(Dir.mktmpdir("formula-render-"))
    (tree / "bin").mkpath
    (tree / "bin" / "dev").write("#!/bin/sh")
    ruby = pin(:ruby, "ruby", version: "4.0.6", tap: "d3mlabs/d3mlabs", metadata: { "version_suffix" => "4.0.6" })
    gem = pin(:bundler, "cli-ui", version: "2.7.0", digest: "SHA256=ab")
    none = Dev::Lifecycle::Manifest::Release::CarriedExports.none

    When
    with_gem = render.install("dev-core", tree, carries: none, deps: [ruby, gem])
    without = render.install("dev-core", tree, carries: none, deps: [ruby])

    Then "the pointer follows the tree; the keg's gem vendors; the pointer stands without gems"
    with_gem == [
      "# rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten",
      '(libexec/"dev-core").install Dir["*"]',
      '(libexec/"dev-core/ruby").make_symlink formula_opt_bin("d3mlabs/d3mlabs/ruby@4.0.6")/"ruby"',
      'ENV["GEM_HOME"] = libexec',
      'ENV["GEM_PATH"] = libexec',
      "resources.each { |r| system formula_opt_bin(\"d3mlabs/d3mlabs/ruby@4.0.6\")/\"gem\", \"install\", r.cached_download, \"--no-document\", \"--ignore-dependencies\", \"--install-dir\", libexec }",
      'bin.install_symlink libexec/"dev-core/bin/dev"',
    ]
    without == [
      "# rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten",
      '(libexec/"dev-core").install Dir["*"]',
      '(libexec/"dev-core/ruby").make_symlink formula_opt_bin("d3mlabs/d3mlabs/ruby@4.0.6")/"ruby"',
      'bin.install_symlink libexec/"dev-core/bin/dev"',
    ]

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a whole formula, for a target the tap has none for: the class named as brew names it, desc, homepage, the stable spec, and the three regions with their markers" do
    Given
    spec = Dev::Deps::FormulaFile::StableSpec.new(
      url: URI.parse("https://github.com/d3mlabs/dev/releases/download/v0.8.0/dev-core-0.8.0.zip"), sha256: "ab" * 32,
    )

    When
    text = render.whole(
      "dev-core", desc: "The org-blank tool", spec:,
      deps: ['depends_on "gh"'], resources: ["# none"], install: ['(libexec/"dev-core").install Dir["*"]'],
    )

    Then
    text == <<~RUBY
      # dev-core: authored by `dev deploy brew` from the dev-core release. The regions
      # between a `# dev:…` marker and its `# dev:end` are rewritten on every deploy
      # that moves this formula; what is outside them is yours to edit.
      class DevCore < Formula
        desc "The org-blank tool"
        homepage "https://github.com/d3mlabs/dev"
        url "https://github.com/d3mlabs/dev/releases/download/v0.8.0/dev-core-0.8.0.zip"
        sha256 "#{"ab" * 32}"

        # dev:deps
        depends_on "gh"
        # dev:end

        # dev:resources
        # none
        # dev:end

        def install
          # dev:install
          (libexec/"dev-core").install Dir["*"]
          # dev:end
        end
      end
    RUBY
  end

  test "the class name is brew's: #{name} → #{class_name}" do
    Expect
    Dev::Deps::FormulaRender.class_name(name) == class_name

    Where
    name                 | class_name
    "dev-core"           | "DevCore"
    "dev"                | "Dev"
    "ruby@4.0.6"         | "RubyAT406"
    "wwise-cli"          | "WwiseCli"
    "snappy_tool.plus+"  | "SnappyToolPlusx"
  end
end

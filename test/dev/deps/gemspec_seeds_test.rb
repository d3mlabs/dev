# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/gemspec_seeds"
require "fileutils"
require "open3"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::GemspecSeedsTest < Minitest::Test
  # The machine's own git identity kept out: only what the test writes
  # into the repository counts.
  GIT_ISOLATION = { "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null" }.freeze

  def setup
    @root = Pathname(Dir.mktmpdir("dev-gemspec-seeds-"))
    @env = GIT_ISOLATION.to_h { |key, _| [key, ENV.fetch(key, nil)] }
    GIT_ISOLATION.each { |key, value| ENV[key] = value }
  end

  def teardown
    @env.each { |key, value| ENV[key] = value }
    FileUtils.rm_rf(@root)
    super
  end

  def git(*args)
    _out, err, status = Open3.capture3("git", *args, chdir: @root.to_s)
    raise err unless status.success?
  end

  # A repository with its identity set locally, so the machine's own git
  # config plays no part.
  def repository(name: "JP Duchesne", email: "jp@example.com", origin: "git@github.com:d3mlabs/rspock.git")
    git("init", "-q")
    git("config", "user.name", name) if name
    git("config", "user.email", email) if email
    git("remote", "add", "origin", origin) if origin
  end

  test "the seeds read the repository: authors and email from git config, homepage from origin, license from LICENSE: #{what}" do
    Given
    repository(origin:)
    (@root / "LICENSE").write(license) if license

    When
    seeds = Dev::Deps::GemspecSeeds::Reader.new(project_root: @root).read

    Then
    seeds == Dev::Deps::GemspecSeeds.new(
      authors: ["JP Duchesne"], email: ["jp@example.com"], homepage:, license: spdx,
    )

    Where
    what            | origin                                      | license                                          | homepage                            | spdx
    "ssh, MIT"      | "git@github.com:d3mlabs/rspock.git"         | "MIT License\n\nCopyright (c) 2026 JP"           | "https://github.com/d3mlabs/rspock" | "MIT"
    "https, Apache" | "https://github.com/d3mlabs/rspock.git"     | "                                 Apache License\n                           Version 2.0, January 2004" | "https://github.com/d3mlabs/rspock" | "Apache-2.0"
    "https, no .git" | "https://github.com/d3mlabs/rspock" | "The MIT License (MIT)" | "https://github.com/d3mlabs/rspock" | "MIT"
    "other license" | "git@github.com:d3mlabs/rspock.git"         | "All rights reserved."                           | "https://github.com/d3mlabs/rspock" | nil
    "no license"    | "git@github.com:d3mlabs/rspock.git"         | nil                                              | "https://github.com/d3mlabs/rspock" | nil
  end

  test "what the repository cannot tell is left empty: #{what}" do
    Given
    repository(name:, email:, origin:)

    When
    seeds = Dev::Deps::GemspecSeeds::Reader.new(project_root: @root).read

    Then
    seeds == Dev::Deps::GemspecSeeds.new(authors:, email: emails, homepage:)

    Where
    what            | name  | email    | origin                      | authors | emails    | homepage
    "no identity"   | nil   | nil      | "git@github.com:d/r.git"    | []      | []        | "https://github.com/d/r"
    "no origin"     | "JP"  | "jp@x"   | nil                         | ["JP"]  | ["jp@x"]  | nil
    "a non-github origin" | "JP" | "jp@x" | "https://gitlab.com/d/r.git" | ["JP"] | ["jp@x"] | "https://gitlab.com/d/r"
  end

  test "a directory that is no repository seeds nothing" do
    When
    seeds = Dev::Deps::GemspecSeeds::Reader.new(project_root: @root).read

    Then
    seeds == Dev::Deps::GemspecSeeds.new
  end

  test "a machine without git seeds nothing from it: the LICENSE still reads" do
    Given "a LICENSE, and a PATH holding no git"
    (@root / "LICENSE").write("MIT License\n\nCopyright (c) 2026\n")
    path = ENV.fetch("PATH")
    no_git_dir = Dir.mktmpdir("dev-no-git-")
    ENV["PATH"] = no_git_dir

    When
    seeds = Dev::Deps::GemspecSeeds::Reader.new(project_root: @root).read

    Then
    seeds == Dev::Deps::GemspecSeeds.new(license: "MIT")

    Cleanup
    ENV["PATH"] = path
    FileUtils.rm_rf(no_git_dir)
  end
end

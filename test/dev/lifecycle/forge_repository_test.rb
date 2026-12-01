# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "open3"
require "pathname"
require "tmpdir"

# The checkout's repository on the forge, read from its origin remote over
# real repositories in temporary directories.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ForgeRepositoryTest < Minitest::Test
  def setup
    @root = Pathname(Dir.mktmpdir("forge-repository-"))
    Open3.capture2e("git", "-C", @root.to_s, "init", "-q")
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def git
    Dev::Lifecycle::Git.new(root: @root)
  end

  test "the slug is owner/repo of the origin remote, however the URL spells it: #{url}" do
    Given
    Open3.capture2e("git", "-C", @root.to_s, "remote", "add", "origin", url)

    When
    repository = Dev::Lifecycle::ForgeRepository.of(git: git)

    Then
    repository.slug == "JPDuchesne/satisfactory-mod-base"
    repository.to_s == "JPDuchesne/satisfactory-mod-base"
    repository == Dev::Lifecycle::ForgeRepository.new(slug: "JPDuchesne/satisfactory-mod-base")

    Where
    url
    "https://github.com/JPDuchesne/satisfactory-mod-base"
    "https://github.com/JPDuchesne/satisfactory-mod-base.git"
    "git@github.com:JPDuchesne/satisfactory-mod-base.git"
    "ssh://git@github.com/JPDuchesne/satisfactory-mod-base/"
  end

  test "a checkout with no origin is refused, naming the checkout" do
    When
    Dev::Lifecycle::ForgeRepository.of(git: git)

    Then
    error = raises Dev::Lifecycle::ForgeRepository::NoOriginError
    error.message == "#{@root} has no origin remote — a release lives under the checkout's repository on the forge"
  end

  test "an origin that is not on github.com is refused, naming the URL" do
    Given
    Open3.capture2e("git", "-C", @root.to_s, "remote", "add", "origin", "https://gitlab.com/d3mlabs/dev.git")

    When
    Dev::Lifecycle::ForgeRepository.of(git: git)

    Then
    error = raises Dev::Lifecycle::ForgeRepository::NotOnTheForgeError
    error.message == "origin of #{@root} is https://gitlab.com/d3mlabs/dev.git, not a github.com repository"
  end
end

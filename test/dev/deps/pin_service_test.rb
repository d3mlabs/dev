# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/brew_scheme"
require "dev/deps/declaration"
require "dev/deps/dependency"
require "dev/deps/pep440_scheme"
require "dev/deps/pin_service"
require "dev/deps/requirement"
require "dev/deps/scope"
require "dev/deps/scoped_declaration"
require "dev/deps/steam_scheme"

transform!(RSpock::AST::Transformation)
class Dev::Deps::PinServiceTest < Minitest::Test
  def pin(name, integration: :brew, group: :build, version: "4.4.4", source: "homebrew/core@abc", metadata: {})
    Dev::Deps::Dependency.new(name:, integration:, group:, version:, hash: nil, source:, metadata:)
  end

  def declared(name, integration: :brew, requirement: nil, source: nil, group: :build, host: nil, env: nil, revision: nil)
    Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(
        name:, integration:, requirement: Dev::Deps::Requirement.parse(requirement), source:, revision:,
      ),
      scope: Dev::Deps::Scope.new(group:, host:, env:),
    )
  end

  def match
    Dev::Deps::PinService.new(schemes: { brew: Dev::Deps::BrewScheme.new, pip: Dev::Deps::Pep440Scheme.new, steam: Dev::Deps::SteamScheme.new })
  end

  test "a pin answers the declaration it was resolved from" do
    Expect
    match.satisfies?(pin("cmake"), declared("cmake"))
  end

  test "a pin answers only a declaration with the same group and scope" do
    Expect
    match.satisfies?(pin("cmake", group: :build), declared("cmake", group: :app)) == false
    match.satisfies?(pin("cmake", metadata: { "host" => "darwin" }), declared("cmake", host: "darwin"))
    match.satisfies?(pin("cmake", metadata: { "host" => "darwin" }), declared("cmake")) == false
    match.satisfies?(pin("cmake"), declared("cmake", env: "ci")) == false
  end

  test "a pin whose declared source the declaration no longer names does not answer it" do
    Expect
    match.satisfies?(pin("cmake", metadata: { "tap" => "homebrew/core" }), declared("cmake", source: "homebrew/core"))
    match.satisfies?(pin("cmake", metadata: { "tap" => "homebrew/core" }), declared("cmake", source: "d3mlabs/tap")) == false
  end

  test "a #{integration} pin's declared source is read back from the pin's #{key}" do
    Given
    locked = pin("thing", integration:, group: :app, version: "1.0.0", source: nil, metadata: { key => "the/source" })

    Expect
    match.satisfies?(locked, declared("thing", integration:, group: :app, source: "the/source"))
    match.satisfies?(locked, declared("thing", integration:, group: :app, source: "another/source")) == false

    Where
    integration | key
    :ruby       | "tap"
    :python     | "tap"
    :cmake      | "repo"
    :gh         | "repo"
    :url        | "url"
    :egs        | "url"
  end

  test "an image pin's declared source is its floor at its tag" do
    Given
    image = pin("ue", integration: :image, group: :app, version: "5.8-3", source: nil, metadata: { "from" => "ghcr.io/x/ue" })

    Expect
    match.satisfies?(image, declared("ue", integration: :image, group: :app, source: "ghcr.io/x/ue:5.8-3"))
    match.satisfies?(image, declared("ue", integration: :image, group: :app, source: "ghcr.io/x/ue:5.8-4")) == false
  end

  test "a steam pin's declared source is its app on its branch" do
    Given
    server = pin("SatisfactoryServer", integration: :steam, group: :integration, version: "27064768", source: nil,
      metadata: { "app" => "1690800", "branch" => "public", "host" => "linux" })

    Expect
    match.satisfies?(server, declared("SatisfactoryServer", integration: :steam, group: :integration, host: "linux",
      source: "1690800/public", requirement: "27064768"))
    match.satisfies?(server, declared("SatisfactoryServer", integration: :steam, group: :integration, host: "linux",
      source: "1690800/experimental", requirement: "27064768")) == false
  end

  test "a channel with no declared source compares the name alone" do
    Expect
    match.satisfies?(pin("numpy", integration: :pip, group: :app, version: "2.1.0"), declared("numpy", integration: :pip, group: :app))
  end

  test "a pin answers a declaration whose requirement admits its version" do
    Expect
    match.satisfies?(pin("cmake", version: "4.4.4"), declared("cmake", requirement: "^4.4"))
    match.satisfies?(pin("cmake", version: "3.9.0"), declared("cmake", requirement: "^4.4")) == false
    match.satisfies?(pin("cmake", version: "not-a-version"), declared("cmake", requirement: "^4.4")) == false
  end

  test "a pin without a version (a cask) answers an unconstrained declaration and no other" do
    Given
    cask = pin("blender", integration: :cask, group: :asset, version: nil, source: nil, metadata: { "cask" => true, "host" => "darwin" })

    Expect
    match.satisfies?(cask, declared("blender", integration: :cask, group: :asset, host: "darwin"))
    match.satisfies?(cask, declared("blender", integration: :cask, group: :asset, host: "darwin", requirement: ">= 4")) == false
    match.satisfies?(pin("cmake", version: nil), declared("cmake", requirement: "^4.4")) == false
  end

  test "a declaration addressing a revision is answered by that revision only" do
    Expect
    match.satisfies?(pin("gh", integration: :gh, version: "b" * 40), declared("gh", integration: :gh, revision: "b" * 40))
    match.satisfies?(pin("gh", integration: :gh, version: "a" * 40), declared("gh", integration: :gh, revision: "b" * 40)) == false
  end

  test "an integration with no scheme answers an unconstrained declaration and no other" do
    Expect
    match.satisfies?(pin("tool", integration: :url, version: "1"), declared("tool", integration: :url))
    match.satisfies?(pin("tool", integration: :url, version: "1"), declared("tool", integration: :url, requirement: ">= 2")) == false
  end
end

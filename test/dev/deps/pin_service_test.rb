# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/brew_cask_repository"
require "dev/deps/brew_repository"
require "dev/deps/brew_scheme"
require "dev/deps/declaration"
require "dev/deps/dependency"
require "dev/deps/gh_repository"
require "dev/deps/oci_repository"
require "dev/deps/pep440_scheme"
require "dev/deps/pin_service"
require "dev/deps/pip_repository"
require "dev/deps/requirement"
require "dev/deps/scope"
require "dev/deps/scoped_declaration"
require "dev/deps/steam_repository"
require "dev/deps/steam_scheme"
require "dev/deps/url_repository"

transform!(RSpock::AST::Transformation)
class Dev::Deps::PinServiceTest < Minitest::Test
  CORE = Dev::Deps::TapName.new(name: "homebrew/core")
  OTHER_TAP = Dev::Deps::TapName.new(name: "d3mlabs/tap")
  FLOOR = Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "x/ue", tag: "5.8-3")
  NEXT_FLOOR = Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "x/ue", tag: "5.8-4")
  PUBLIC = Dev::Deps::SteamBranch.new(app: "1690800")
  EXPERIMENTAL = Dev::Deps::SteamBranch.new(app: "1690800", branch: "experimental")

  def pin(name, integration: :brew, group: :build, version: "4.4.4", source: "homebrew/core@abc", metadata: {})
    Dev::Deps::Dependency.new(name:, integration:, group:, version:, hash: nil, source:, metadata:)
  end

  def declared(name, integration: :brew, requirement: nil, coordinate: nil, group: :build, host: nil, env: nil, revision: nil,
               environment: nil)
    Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(
        name:, integration:, requirement: Dev::Deps::Requirement.parse(requirement), coordinate:, revision:,
      ),
      scope: Dev::Deps::Scope.new(group:, host:, env:, environment:),
    )
  end

  # The repositories answer a pin's address (Repository#address_of); the schemes
  # answer whether its version is still asked for.
  def match
    Dev::Deps::PinService.new(
      repositories: {
        brew: Dev::Deps::BrewRepository.new, cask: Dev::Deps::BrewCaskRepository.new, pip: Dev::Deps::PipRepository.new,
        gh: Dev::Deps::GhRepository.new, image: Dev::Deps::OciRepository.new, steam: Dev::Deps::SteamRepository.new(ui: RecordingUi.new),
        url: Dev::Deps::UrlRepository.new,
      },
      schemes: { brew: Dev::Deps::BrewScheme.new, pip: Dev::Deps::Pep440Scheme.new, steam: Dev::Deps::SteamScheme.new },
    )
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

  test "a pin answers a row written in an environment it is held in; a universal pin answers every row; a held pin never answers a universal row (dev#875)" do
    Given
    linux_image = Dev::Deps::Environment::Image.new(name: "app-linux")
    mac = Dev::Deps::Environment::Host.new(os: :darwin)
    held = pin("zstd", metadata: { "environments" => { "image" => ["app-linux"] } })
    universal = pin("zstd")

    Expect
    match.satisfies?(held, declared("zstd", environment: linux_image))
    match.satisfies?(held, declared("zstd", environment: mac)) == false
    match.satisfies?(held, declared("zstd")) == false
    match.satisfies?(universal, declared("zstd", environment: linux_image))
    match.satisfies?(universal, declared("zstd"))
  end

  test "a pin answers only a declaration of the package its repository says it is: #{channel}" do
    Given "a pin as its repository minted it"
    locked = pin("thing", integration:, group: :app, version:, source: nil, metadata:)

    Expect "the repository reads the address back from the pin (Repository#address_of); the declaration names it or another"
    match.satisfies?(locked, declared("thing", integration:, group: :app, coordinate: same, requirement:))
    match.satisfies?(locked, declared("thing", integration:, group: :app, coordinate: other, requirement:)) == false

    Where
    channel          | integration | version    | metadata                                     | same   | other        | requirement
    "a brew tap"     | :brew       | "4.4.4"    | { "tap" => "homebrew/core" }                 | CORE   | OTHER_TAP    | nil
    "an image floor" | :image      | "5.8-3"    | { "from" => "ghcr.io/x/ue" }                 | FLOOR  | NEXT_FLOOR   | nil
    "a steam branch" | :steam      | "27064768" | { "app" => "1690800", "branch" => "public" } | PUBLIC | EXPERIMENTAL | "27064768"
  end

  test "a channel with no coordinate compares the name alone" do
    Expect
    match.satisfies?(pin("numpy", integration: :pip, group: :app, version: "2.1.0"), declared("numpy", integration: :pip, group: :app))
    match.satisfies?(pin("numpy", integration: :pip, group: :app, version: "2.1.0"), declared("scipy", integration: :pip, group: :app)) == false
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
    slug = Dev::Deps::RepoSlug.new(slug: "d3mlabs/gh")
    pinned = pin("gh", integration: :gh, version: "b" * 40, metadata: { "repo" => "d3mlabs/gh" })
    match.satisfies?(pinned, declared("gh", integration: :gh, coordinate: slug, revision: "b" * 40))
    match.satisfies?(pinned, declared("gh", integration: :gh, coordinate: slug, revision: "a" * 40)) == false
  end

  test "an integration with no scheme answers an unconstrained declaration and no other" do
    Expect
    url = Dev::Deps::Url.new(url: "https://example.com/tool.zip")
    pinned = pin("tool", integration: :url, version: "1", metadata: { "url" => url.url })
    match.satisfies?(pinned, declared("tool", integration: :url, coordinate: url))
    match.satisfies?(pinned, declared("tool", integration: :url, coordinate: url, requirement: ">= 2")) == false
  end
end

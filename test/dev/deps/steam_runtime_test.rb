# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency"
require "dev/deps/local_store"
require "dev/deps/steam_integration"
require "dev/deps/steam_runtime"
require "dev/lifecycle/platform"
require "fileutils"
require "pathname"
require "tmpdir"

# The depot as a runtime, over a real store in a temp data root: its root
# is the install under the published tree, its platform the pin's one
# target's.
transform!(RSpock::AST::Transformation)
class Dev::Deps::SteamRuntimeTest < Minitest::Test
  def setup
    @dir = Pathname(Dir.mktmpdir("steam-runtime-"))
    @store = Dev::Deps::LocalStore.new(data_root: @dir.to_s)
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  def pin(targets: { "SatisfactoryServer-linux64" => {} })
    Dev::Deps::Dependency.new(
      name: "SatisfactoryServer", integration: :steam, group: :integration, version: "15321746", hash: nil,
      metadata: { "app" => "1690800", "branch" => "public", "targets" => targets },
    )
  end

  test "an installed depot's root is the install directory under its published tree" do
    Given "the depot published as its install does"
    published = @store.publish_tree(Dev::Deps::SteamIntegration.tree_key(pin)) do |staging|
      (staging / Dev::Deps::SteamIntegration::SERVER_SUBDIR).mkpath
      staging
    end

    Expect
    Dev::Deps::SteamRuntime.new(store: @store).root_of(pin) == published / "install"
  end

  test "a pinned depot not installed on this host is refused naming the install" do
    When
    Dev::Deps::SteamRuntime.new(store: @store).root_of(pin)

    Then
    e = raises Dev::Deps::SteamRuntime::NotInstalledError
    e.message == "SatisfactoryServer@15321746 is pinned but not installed on this host — run `dev up`"
  end

  test "the runtime executes the pin's one target's platform: #{target} → #{expected.serialize}" do
    Expect
    Dev::Deps::SteamRuntime.new(store: @store).platform_of(pin(targets: { target => {} })) == expected

    Where
    target                       | expected
    "SatisfactoryServer-linux64" | Dev::Lifecycle::Platform::Linux64
    "SatisfactoryServer-win64"   | Dev::Lifecycle::Platform::Win64
    "SatisfactoryServer"         | Dev::Lifecycle::Platform::Linux64
  end
end

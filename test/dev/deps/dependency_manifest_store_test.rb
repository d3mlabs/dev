# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency_manifest_store"
require "tmpdir"

# DependencyManifestStore over a real directory: the manifest read as a Config.
transform!(RSpock::AST::Transformation)
class Dev::Deps::DependencyManifestStoreTest < Minitest::Test
  def setup
    @dir = Pathname.new(Dir.mktmpdir("dev-manifest-store-test-"))
    @store = Dev::Deps::DependencyManifestStore.new(dir: @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  test "path is the directory's dependencies.rb, and exists? whether it is there" do
    Given "an empty directory"

    Expect
    @store.path == @dir / "dependencies.rb"
    !@store.exists?
  end

  test "read evaluates the manifest into its Config" do
    Given "a manifest declaring one brew formula"
    File.write(@store.path, "Dev::Deps.define { brew \"cmake\", \"^3.31\" }\n")

    When "reading"
    config = @store.read

    Then "the config carries the declaration, and the directory exists"
    @store.exists?
    config.declarations.map(&:name) == ["cmake"]
  end

  test "read refuses a missing manifest by name" do
    Given "no manifest"

    Expect
    assert_raises(Dev::Deps::ManifestNotFoundError) { @store.read }.message.include?("dependencies.rb")
  end

  test "read refuses a manifest that never calls define, by name" do
    Given "a manifest that never calls define"
    File.write(@store.path, "1\n")

    Expect
    assert_raises(Dev::Deps::UndefinedManifestError) { @store.read }.message.include?("never calls Dev::Deps.define")
  end
end

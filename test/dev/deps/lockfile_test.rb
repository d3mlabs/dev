# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_id"
require "support/value_semantics_assertions"
require "dev/deps/lockfile"
require "dev/deps/dependency"
require "dev/deps/selection"
require "dev/deps/selection_rule"

transform!(RSpock::AST::Transformation)
class Dev::Deps::LockfileTest < Minitest::Test
  include ValueSemanticsAssertions

  def pin(name, integration, group: :app, version: "1.0", source: "src", **metadata)
    Dev::Deps::Dependency.new(
      name:, integration:, group:, version:, hash: nil, source:, metadata: metadata.transform_keys(&:to_s),
    )
  end

  test "two locks with the same pins are the same lock; a pin's resolution-time members do not count" do
    Given "a pin as the resolver minted it and as the lock reads it back"
    rule = Dev::Deps::SelectionRule::Greatest.new(beside: [])
    minted = pin("boost", :cmake).with(rule:, post_install: ->(_dep, _root) {})
    read_back = pin("boost", :cmake)

    Expect
    assert_value_semantics Dev::Deps::Lockfile.new([minted]),
      equal_to: Dev::Deps::Lockfile.new([read_back]),
      unequal_to: [
        Dev::Deps::Lockfile.new([pin("boost", :cmake, version: "1.1")]),
        Dev::Deps::Lockfile.new([pin("boost", :brew)]),
        Dev::Deps::Lockfile.new([read_back, pin("zlib", :brew)]),
        Dev::Deps::Lockfile::EMPTY,
      ]
  end

  test "of and images select by integration, in lock order" do
    Given "a lock with two images among other pins"
    lockfile = Dev::Deps::Lockfile.new([
      pin("zlib", :brew),
      pin("snappy-linux", :image, from: "ghcr.io/d3mlabs/base"),
      pin("boost", :cmake),
      pin("snappy-server", :image, from: "ghcr.io/d3mlabs/base"),
    ])

    Expect
    lockfile.images.map(&:name) == ["snappy-linux", "snappy-server"]
    lockfile.of(:brew).map(&:name) == ["zlib"]
    lockfile.of(:ruby) == []
  end

  test "groups names every group the lock pins in, once each, in first-pinned order" do
    Given "pins over three groups, the root twice"
    lockfile = Dev::Deps::Lockfile.new([
      pin("zlib", :brew, group: :project),
      pin("cmake", :brew, group: :build),
      pin("shellcheck", :brew, group: :shell),
      pin("boost", :cmake, group: :project),
    ])

    Expect
    lockfile.groups == [:project, :build, :shell]
    Dev::Deps::Lockfile::EMPTY.groups == []
  end

  test "pin finds by identity — integration and name — so the same name under two integrations is two pins" do
    Given "zlib under cmake and brew"
    lockfile = Dev::Deps::Lockfile.new([pin("zlib", :cmake, version: "1.3.1"), pin("zlib", :brew, version: "1.3")])

    Expect
    lockfile.pin(Dev::Deps::PackageId.new(integration: :brew, name: "zlib")).version == "1.3"
    lockfile.pin(Dev::Deps::PackageId.new(integration: :cmake, name: "zlib")).version == "1.3.1"
    lockfile.pin(Dev::Deps::PackageId.new(integration: :pip, name: "zlib")).nil?
  end

  test "unkeepable names the pins with a version and no source" do
    Given "a sourced formula, a steam branch tip, and a versionless cask"
    lockfile = Dev::Deps::Lockfile.new([
      pin("zlib", :brew),
      pin("SatisfactoryServer", :steam, source: nil, app: "1690800"),
      pin("docker", :cask, version: nil, source: nil),
    ])

    Expect
    lockfile.unkeepable.map(&:name) == ["SatisfactoryServer"]
  end

  test "empty? and EMPTY: the lock of a project that declares nothing" do
    Expect
    Dev::Deps::Lockfile::EMPTY.empty?
    Dev::Deps::Lockfile::EMPTY.pins == []
    !Dev::Deps::Lockfile.new([pin("zlib", :brew)]).empty?
  end

  test "installable applies env, host, groups, except and integration types as one pure filter, in lock order" do
    Given "pins spanning groups, hosts and envs"
    lockfile = Dev::Deps::Lockfile.new([
      pin("cmake", :brew, group: :build),
      pin("xcodes", :brew, group: :build, host: "darwin"),
      pin("powershell", :brew, group: :build, env: "ci"),
      pin("rake", :bundler),
      pin("rspock", :bundler, group: :test),
    ])

    Expect "each selection names exactly the pins it should"
    lockfile.installable(env:, host:, selection: Dev::Deps::Selection.new(groups:, except:, integration_types:)).map(&:name) == names

    Where
    env   | host    | groups        | except   | integration_types | names
    nil   | nil     | nil           | []       | nil               | ["cmake", "xcodes", "powershell", "rake", "rspock"]
    "dev" | "linux" | nil           | []       | nil               | ["cmake", "rake", "rspock"]
    "ci"  | "linux" | [:build]      | []       | nil               | ["cmake", "powershell"]
    nil   | nil     | nil           | [:build] | nil               | ["rake", "rspock"]
    nil   | nil     | [:app, :test] | [:test]  | nil               | ["rake"]
    nil   | nil     | nil           | []       | [:bundler]        | ["rake", "rspock"]
    "ci"  | "linux" | [:build]      | []       | [:brew]           | ["cmake", "powershell"]
  end
end

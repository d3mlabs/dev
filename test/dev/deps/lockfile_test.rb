# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_id"
require "support/value_semantics_assertions"
require "dev/deps/lock_entry"
require "dev/deps/lockfile"
require "dev/deps/dependency"
require "dev/deps/selection"
require "dev/deps/selection_rule"

transform!(RSpock::AST::Transformation)
class Dev::Deps::LockfileTest < Minitest::Test
  include ValueSemanticsAssertions

  LINUX_HOST = Dev::Deps::Environment::Host.new(os: :linux)

  def pin(name, integration, group: :app, env: nil, environments: nil, version: "1.0", source: "src", **metadata)
    placement = Dev::Deps::Placement.new(group:, env:, environments: environments && Dev::Deps::LockEntry.new.environments("environments" => environments))
    Dev::Deps::Dependency.new(
      name:, integration:, placement:, version:, hash: nil, source:, metadata: metadata.transform_keys(&:to_s),
    )
  end

  test "two locks with the same pins are the same lock; a pin's resolution-time members do not count" do
    Given "a pin as the resolver minted it and as the lock reads it back"
    rule = Dev::Deps::SelectionRule::Greatest.new(beside: [])
    minted = pin("boost", :cmake).with(rule:)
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

  test "integrations_by_group: the kinds of pin each group holds, groups and kinds each once in first-pinned order" do
    Given
    lockfile = Dev::Deps::Lockfile.new([
      pin("ruby", :ruby, group: :project),
      pin("python", :python, group: :project),
      pin("snappy-linux", :image, group: :project, from: "ghcr.io/d3mlabs/base"),
      pin("clang-format", :pip, group: :style),
      pin("black", :pip, group: :style),
      pin("zlib", :brew, group: :project),
    ])

    Expect
    lockfile.integrations_by_group == { project: [:ruby, :python, :image, :brew], style: [:pip] }
    Dev::Deps::Lockfile::EMPTY.integrations_by_group == {}
  end

  test "environments_by_group: where each group exists — everywhere (nil) once any pin of it is universal, else the union of where its pins are held (dev#879)" do
    Given "build spans a universal row, editor is the Mac host's alone, sdk is held in each of two environments by two pins, game is the image's"
    lockfile = Dev::Deps::Lockfile.new([
      pin("msvc-wine", :gh, group: :build, environments: { "image" => ["app-linux"] }),
      pin("zstd", :brew, group: :build),
      pin("UnrealEngineMac", :gh, group: :editor, environments: { "host" => ["darwin"] }),
      pin("xcode", :xcode, group: :editor, environments: { "host" => ["darwin"] }),
      pin("VendorSDK-Win", :gh, group: :sdk, environments: { "image" => ["app-win"] }),
      pin("VendorSDK-Linux", :gh, group: :sdk, environments: { "image" => ["app-linux"] }),
      pin("UnrealEngine", :gh, group: :game, environments: { "host" => ["linux"], "image" => ["app-linux"] }),
    ])

    Expect
    lockfile.environments_by_group == {
      build: nil,
      editor: Set[Dev::Deps::Environment::Host.new(os: :darwin)],
      sdk: Set[Dev::Deps::Environment::Image.new(name: "app-win"), Dev::Deps::Environment::Image.new(name: "app-linux")],
      game: Set[Dev::Deps::Environment::Host.new(os: :linux), Dev::Deps::Environment::Image.new(name: "app-linux")],
    }
    Dev::Deps::Lockfile::EMPTY.environments_by_group == {}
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

  test "installable applies env, environment, groups, except and integration types as one pure filter, in lock order" do
    Given "pins spanning groups, environments and envs"
    lockfile = Dev::Deps::Lockfile.new([
      pin("cmake", :brew, group: :build),
      pin("xcodes", :brew, group: :build, environments: { "host" => ["darwin"] }),
      pin("powershell", :brew, group: :build, env: "ci"),
      pin("rake", :bundler),
      pin("rspock", :bundler, group: :test),
    ])

    Expect "each selection names exactly the pins it should"
    lockfile.installable(env:, environment:, selection: Dev::Deps::Selection.new(groups:, except:, integration_types:)).map(&:name) == names

    Where
    env   | environment | groups        | except   | integration_types | names
    nil   | nil         | nil           | []       | nil               | ["cmake", "xcodes", "powershell", "rake", "rspock"]
    "dev" | LINUX_HOST  | nil           | []       | nil               | ["cmake", "rake", "rspock"]
    "ci"  | LINUX_HOST  | [:build]      | []       | nil               | ["cmake", "powershell"]
    nil   | nil         | nil           | [:build] | nil               | ["rake", "rspock"]
    nil   | nil         | [:app, :test] | [:test]  | nil               | ["rake"]
    nil   | nil         | nil           | []       | [:bundler]        | ["rake", "rspock"]
    "ci"  | LINUX_HOST  | [:build]      | []       | [:brew]           | ["cmake", "powershell"]
  end

  test "installable keeps the pins the installing environment holds: universal ones everywhere, held ones where held (dev#875)" do
    Given "a universal pin, one the Linux image holds, one the Mac host holds, one both hold"
    lockfile = Dev::Deps::Lockfile.new([
      pin("cmake", :brew, group: :build),
      pin("msvc-wine", :gh, group: :build, environments: { "image" => ["app-linux"] }),
      pin("xcodes", :brew, group: :build, environments: { "host" => ["darwin"] }),
      pin("zstd", :brew, group: :build, environments: { "host" => ["darwin"], "image" => ["app-linux"] }),
    ])

    Expect
    lockfile.installable(environment:).map(&:name) == names

    Where
    environment                                          | names
    nil                                                  | ["cmake", "msvc-wine", "xcodes", "zstd"]
    Dev::Deps::Environment::Image.new(name: "app-linux") | ["cmake", "msvc-wine", "zstd"]
    Dev::Deps::Environment::Host.new(os: :darwin)        | ["cmake", "xcodes", "zstd"]
    Dev::Deps::Environment::Host.new(os: :linux)         | ["cmake"]
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps"
require "dev/deps/integration_needs"
require "dev/deps/lockfile_store"
require "dev/deps/registry"
require "dev/lifecycle/manifest"
require "dev/deps/xcode_integration"
require "dev/deps/wwise_integration"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::IntegrationNeedsTest < Minitest::Test
  # An Integration subclass declaring the group of dev's lock that holds its
  # tooling, or none.
  def integration(tooling_group: nil)
    Class.new(Dev::Deps::Integration) do
      define_singleton_method(:tooling_group) { tooling_group }
    end
  end

  def pin(name, integration:, group:, version: "1.0.0", environments: nil, metadata: {})
    Dev::Deps::Dependency.new(name:, integration:, placement: Dev::Deps::Placement.new(group:, environments:), version:, hash: nil, metadata:)
  end

  def setup
    @dir = Pathname(Dir.mktmpdir("dev-needs-test-"))
    @store = Dev::Deps::LockfileStore.new(dir: @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  test "table hands each integration the pins of its tooling group, as dev's lock carries them; integrations declaring no group are absent" do
    Given "dev's lock pinning a tool in each of two groups and one in the root, and three integrations"
    @store.write(Dev::Deps::Lockfile.new([
      pin("ruby", integration: :ruby, group: :project, version: "4.0.6"),
      pin("tool-cli", integration: :brew, group: :tool, version: "2.2.1", environments: [Dev::Deps::Environment::Host.new(os: :darwin)],
        metadata: { "tap" => "acme/tools", "tap_commit" => "abc" }),
      pin("other-cli", integration: :brew, group: :other, version: "0.1.0"),
    ]))
    with_group = integration(tooling_group: :tool)
    bare = integration

    When "building the table"
    table = Dev::Deps::IntegrationNeeds.new(lock_store: @store).table({ tool: with_group, bare: bare })

    Then "the tool integration's need is its group's pin, whole — version, tap, commit, placement — keyed by its symbol"
    table.keys == [:tool]
    table[:tool].map(&:name) == ["tool-cli"]
    table[:tool][0].integration == :brew
    table[:tool][0].version == "2.2.1"
    table[:tool][0].metadata == { "tap" => "acme/tools", "tap_commit" => "abc" }
    table[:tool][0].environments == Set[Dev::Deps::Environment::Host.new(os: :darwin)]
  end

  test "an installed dev reads its needs from the sidecar its install wrote — the pins dev-core carried, whole — before any lock beside it" do
    Given "the sidecar carrying xcodes under the xcode group, and a lock saying otherwise"
    @store.write(Dev::Deps::Lockfile.new([pin("other-cli", integration: :brew, group: :xcode, version: "0.1.0")]))
    sidecar = @dir / Dev::Lifecycle::Manifest::Release::CarriedExports::FILE_NAME
    sidecar.write(Dev::Lifecycle::Manifest::Release::CarriedExports.new({
      xcode: [
        Dev::Deps::PublishedPin.new(
          address: Dev::Deps::PackageAddress.new(integration: :brew, name: "xcodes", coordinate: Dev::Deps::TapName.new(name: "xcodesorg/made")),
          version: "1.6.2", targets: [], source: "xcodesorg/made@def456",
          metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456", "environments" => { "host" => ["darwin"] } },
        ),
      ],
    }).render)

    When
    table = Dev::Deps::IntegrationNeeds.new(lock_store: @store, sidecar:).table({ xcode: integration(tooling_group: :xcode), bare: integration })

    Then
    table.keys == [:xcode]
    table[:xcode].map(&:name) == ["xcodes"]
    table[:xcode][0].group == :xcode
    table[:xcode][0].version == "1.6.2"
    table[:xcode][0].source == "xcodesorg/made@def456"
    table[:xcode][0].metadata == { "tap" => "xcodesorg/made", "tap_commit" => "def456" }
    table[:xcode][0].environments == Set[Dev::Deps::Environment::Host.new(os: :darwin)]
  end

  test "a tooling group the lock does not hold is an empty need set: the integration shells to a tool nothing locked" do
    Given
    @store.write(Dev::Deps::Lockfile.new([pin("ruby", integration: :ruby, group: :project)]))

    Expect
    Dev::Deps::IntegrationNeeds.new(lock_store: @store).table({ tool: integration(tooling_group: :tool) }) == { tool: [] }
  end

  test "neither sidecar nor lock beside dev — a dev-core installed before either shipped — is no needs at all, not a failure" do
    Expect
    Dev::Deps::IntegrationNeeds.new(lock_store: @store).table({ tool: integration(tooling_group: :tool) }) == { tool: [] }
  end

  test "table refuses a tooling group holding a pin of the integration's own type" do
    Given "a lock whose tool group pins through the integration's own verb"
    @store.write(Dev::Deps::Lockfile.new([pin("myself", integration: :selfish, group: :selfish)]))

    When "building the table"
    error = assert_raises(Dev::Deps::IntegrationNeeds::SelfNeedError) do
      Dev::Deps::IntegrationNeeds.new(lock_store: @store).table({ selfish: integration(tooling_group: :selfish) })
    end

    Then
    error.message.include?("myself")
    error.message.include?("selfish")
  end

  test "the default lock is dev's own: the built-in #{symbol} integration's need is its CLI formula as dev locked it" do
    Given "the registry's wired integration classes"
    classes = Dev::Deps::Registry.integration_classes

    When "building the table over dev's lock"
    table = Dev::Deps::IntegrationNeeds.new.table(classes)

    Then "one brew need, with the expected tap, placed where dev's manifest places it, at a version dev's lock carries"
    needs = table.fetch(symbol)
    needs.map(&:name) == [formula]
    needs[0].integration == :brew
    needs[0].metadata["tap"] == tap
    needs[0].environments == environments
    needs[0].version.match?(/\A\d+\.\d+/)
    needs[0].source.to_s.include?("@")

    Where
    symbol | formula     | tap               | environments
    :xcode | "xcodes"    | nil               | Set[Dev::Deps::Environment::Host.new(os: :darwin)]
    :wwise | "wwise-cli" | "d3mlabs/d3mlabs" | nil
  end

  test "built-in integrations other than xcode and wwise declare no tooling group today" do
    Expect
    Dev::Deps::IntegrationNeeds.new.table(Dev::Deps::Registry.integration_classes).keys.sort == [:wwise, :xcode]
  end
end

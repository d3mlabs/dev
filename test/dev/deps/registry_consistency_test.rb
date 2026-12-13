# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/dependency_target_selection"
require "dev/deps/registry"
require "dev/deps/dsl"
require "dev/deps/local_store"
require "dev/deps/lockfile_store"
require "dev/cli/target_declaration_parser"
require "yaml"
require "dev/lifecycle/platform"
require "tmpdir"

# Anti-drift guard for the integration Registry (lib/dev/deps/registry.rb).
#
# Integration wiring used to live in two hand-maintained hashes that nothing kept
# in sync with the classes that existed — which is how LuaRocks shipped resolved
# but never installed. These tests fail the build the instant a repository or
# integration class, or a declaration DSL verb, is added without a registry entry.
transform!(RSpock::AST::Transformation)
class Dev::Deps::RegistryConsistencyTest < Minitest::Test
  # Anchored on the registry's own source file rather than a path relative to
  # this test: a mis-counted `..` would scan an empty directory and pass.
  DEPS_DIR = File.dirname(File.realpath(Object.const_source_location("Dev::Deps::Registry").first))

  # Repositories deliberately not owned by a single integration symbol (none today).
  REPOSITORY_ALLOWLIST = {}.freeze

  # Integrations deliberately not host-wired (none today).
  INTEGRATION_ALLOWLIST = {}.freeze

  # Schemes deliberately not owned by a single integration symbol.
  SCHEME_ALLOWLIST = {
    "version_scheme.rb" => "VersionScheme is the abstract base every scheme subclasses",
    "range_scheme.rb" => "RangeScheme is the abstract base of every scheme with a total order",
  }.freeze

  # Every GroupDSL verb that creates a declaration, mapped to its integration
  # symbol. Adding a new declaration verb must add a Registry entry too.
  DECLARATION_INTEGRATIONS = %i[bundler brew cmake luarocks ficsit gh steam egs xcode wwise pip ruby python image].freeze

  def source_file(klass)
    File.realpath(Object.const_source_location(klass.name).first)
  end

  def deps_files(suffix)
    Dir[File.join(DEPS_DIR, "*#{suffix}.rb")].map { |path| File.basename(path) }
  end

  test "every repository class is wired into the registry or allowlisted" do
    Given "the repository files on disk and the registry's referenced repositories"
    referenced = Dev::Deps::Registry::INTEGRATIONS.map(&:repository).uniq.map { |k| source_file(k) }

    When "checking each *_repository.rb file"
    unwired = deps_files("_repository").reject do |basename|
      REPOSITORY_ALLOWLIST.key?(basename) ||
        referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired"
    assert_empty unwired, "repository classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "every integration class is wired into the registry or allowlisted" do
    Given "the integration files on disk and the registry's referenced integrations"
    referenced = Dev::Deps::Registry::INTEGRATIONS.map(&:integration).compact.uniq.map { |k| source_file(k) }

    When "checking each *_integration.rb file"
    unwired = deps_files("_integration").reject do |basename|
      INTEGRATION_ALLOWLIST.key?(basename) ||
        referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired"
    assert_empty unwired, "integration classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "every publisher class is wired into the registry" do
    Given "the publisher files on disk and the registry's referenced publishers"
    referenced = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:publisher).uniq.map { |k| source_file(k) }

    When "checking each *_publisher.rb file"
    unwired = deps_files("_publisher").reject do |basename|
      referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired — a write side nothing contributes is a channel no project gets"
    assert_empty unwired, "publisher classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "every runtime class is wired into the registry" do
    Given "the runtime files on disk and the registry's referenced runtimes"
    referenced = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:runtime).uniq.map { |k| source_file(k) }

    When "checking each *_runtime.rb file"
    unwired = deps_files("_runtime").reject do |basename|
      referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired — a runtime nothing contributes is a game root `run` never places into"
    assert_empty unwired, "runtime classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "every peer layout class is wired into the registry" do
    Given "the layout files on disk and the registry's referenced layouts"
    referenced = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:peer_layout).uniq.map { |k| source_file(k) }

    When "checking each *_peer_layout.rb file"
    unwired = deps_files("_peer_layout").reject do |basename|
      referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired — a layout nothing contributes is a peer no destination places"
    assert_empty unwired, "peer layout classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "the runtimes and peer layouts build by integration from the table: the depot is the runtime, the mod the peer (dev#851)" do
    Given "a scratch data root"
    dir = Dir.mktmpdir("registry-peers-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)

    When
    runtimes = Dev::Deps::Registry.runtimes(store:)
    layouts = Dev::Deps::Registry.peer_layouts(project_root: Pathname(dir), store:)

    Then
    runtimes.keys == [:steam]
    runtimes.fetch(:steam).is_a?(Dev::Deps::SteamRuntime)
    layouts.keys == [:ficsit]
    layouts.fetch(:ficsit).is_a?(Dev::Deps::FicsitPeerLayout)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "every contributed publisher declares its channel's head strategy: the head rule is dev's, the mechanism each destination's" do
    Given "the publisher classes the registry wires"
    publishers = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:publisher).uniq

    When "asking each which class answers head_strategy"
    undeclared = publishers.reject { |klass| klass.instance_method(:head_strategy).owner == klass }

    Then "each answers for itself — the port's abstract stub is no declaration"
    assert_empty undeclared, "publishers declaring no head strategy: #{undeclared.map(&:name).join(", ")}"
  end

  test "every contributed publisher states what it takes, so the artifact contract is checked when the channel binds (dev#552)" do
    Given "the publisher classes the registry wires"
    publishers = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:publisher).uniq

    When "asking each which methods it owns"
    undeclared = publishers.reject { |klass| klass.instance_method(:takes).owner == klass }

    Then "each declares its own, as it does its head strategy"
    assert_empty undeclared, "publishers declaring what they take: #{undeclared.map(&:name).join(", ")}"
  end

  test "contributed channel names are unique: two entries on one channel would overwrite each other's publisher" do
    Given
    channels = Dev::Deps::Registry::INTEGRATIONS.select(&:publishes?).map(&:channel_name)

    Expect
    channels.uniq == channels
    (channels & Dev::Deps::Registry::INTEGRATIONS.reject(&:publishes?).map(&:channel_name)).empty?
  end

  test "every version scheme class is wired into the registry or allowlisted" do
    Given "the scheme files on disk and the registry's referenced schemes"
    referenced = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:scheme).uniq.map { |k| source_file(k) }

    When "checking each *_scheme.rb file"
    unwired = deps_files("_scheme").reject do |basename|
      SCHEME_ALLOWLIST.key?(basename) ||
        referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired"
    assert_empty unwired, "scheme classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "install_alias entries share their target's integration instance" do
    Given "a scratch project root"
    dir = Dir.mktmpdir("registry-alias-test-")

    When "building host integrations from the registry"
    integrations = Dev::Deps::Registry.host_integrations(
      project_root: Pathname(dir),
      project_name: "proj",
      store: Dev::Deps::LocalStore.new(data_root: dir),
      ui: RecordingUi.new,
    )

    Then ":url deps install through :cmake's instance, so deps.cmake stays whole"
    integrations.fetch(:cmake).equal?(integrations.fetch(:url))
    # The interpreters install through brew's instance, so one activation covers every keg.
    integrations.fetch(:brew).equal?(integrations.fetch(:ruby))
    integrations.fetch(:brew).equal?(integrations.fetch(:python))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pin_taps reaches the brew integration and is off unless asked: #{pin_taps}" do
    Given "a scratch project root"
    dir = Dir.mktmpdir("registry-pin-test-")

    When "building the host's integrations"
    integrations = Dev::Deps::Registry.host_integrations(
      project_root: Pathname(dir), project_name: "proj", store: Dev::Deps::LocalStore.new(data_root: dir), ui: RecordingUi.new, pin_taps: pin_taps,
    )

    Then
    integrations.fetch(:brew).pin_taps? == pin_taps

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    pin_taps
    false
    true
  end

  test "the target selection reaches the ficsit integration and is every target unless the install says (dev#839)" do
    Given "a scratch project root and a selection for one platform"
    dir = Dir.mktmpdir("registry-targets-test-")
    linux_only = Dev::Deps::DependencyTargetSelection.new(platforms: [Dev::Lifecycle::Platform::Linux64])
    arguments = { project_root: Pathname(dir), project_name: "proj", store: Dev::Deps::LocalStore.new(data_root: dir), ui: RecordingUi.new }

    Expect
    Dev::Deps::Registry.host_integrations(**arguments, target_selection: linux_only).fetch(:ficsit).target_selection == linux_only
    Dev::Deps::Registry.host_integrations(**arguments).fetch(:ficsit).target_selection == Dev::Deps::DependencyTargetSelection::ALL
    Dev::Deps::Registry.integrations(**arguments, target_selection: linux_only).fetch(:ficsit).target_selection == linux_only

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "there is one integration set per build host: the registry has no container side (ADR-0008)" do
    Expect "no scope axis and no container-side builder"
    !Dev::Deps::Registry.respond_to?(:container_integrations)
    !Dev::Deps::Registry::Entry.members.include?(:scope)
    !Dev::Deps::Registry.const_defined?(:CONTAINER_SCOPES)
  end

  test "host? is exactly 'has an integration': an aliased, integration-less type installs through its target" do
    Given "an installing entry and an aliased one"
    installing = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :cmake }
    aliased = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :url }

    Expect "the one with an integration installs; the alias rides its target's instance"
    installing.host?
    !aliased.host?
    aliased.install_alias == :cmake
  end

  test "every locker class is wired into the registry" do
    Given "the locker files on disk and the registry's referenced lockers"
    referenced = Dev::Deps::Registry::INTEGRATIONS.filter_map(&:locker).uniq.map { |k| source_file(k) }

    When "checking each *_locker.rb file"
    unwired = deps_files("_locker").reject do |basename|
      referenced.include?(File.realpath(File.join(DEPS_DIR, basename)))
    end

    Then "none are left unwired"
    assert_empty unwired, "locker classes missing from Registry::INTEGRATIONS: #{unwired.join(", ")}"
  end

  test "an integration's tooling is dev's own dependency: its tooling group is pinned in dev's deps.lock, owned and exported by a dev.yml target, and carried by dev-core (dev#911, dev#916)" do
    Given "the integrations declaring a tooling group, dev's lock, and dev's dev.yml targets"
    tooled = Dev::Deps::Registry.integration_classes.filter_map { |symbol, klass| [symbol, klass.tooling_group] if klass.tooling_group }.to_h
    lock = Dev::Deps::LockfileStore.new(dir: Dev::DEV_ROOT).read
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(YAML.safe_load_file(Dev::DEV_ROOT / "dev.yml").fetch("targets"))

    When "checking each"
    unpinned = tooled.reject { |_, group| lock.pins.any? { |pin| pin.group == group } }
    unowned = tooled.reject do |symbol, group|
      target = targets["#{symbol}-integration"]
      target && target.edges_for(nil).deps == [group] && target.edges_for(nil).exports == [group] &&
        target.packager == Dev::Lifecycle::PackagerSpec::None.new
    end
    uncarried = tooled.keys.map { |symbol| "#{symbol}-integration" } - targets.fetch("dev-core").edges_for(nil).carries

    Then "each group holds a pin — the version the install carries to every adopter — a `<symbol>-integration` target with `deps: [<group>]`, `exports: [<group>]` and `packager: none` owns it, and dev-core carries that target"
    assert_empty unpinned, "tooling groups dev's lock does not pin: #{unpinned.inspect} — declare them in dependencies.rb and `dev deps update`"
    assert_empty unowned, "tooling groups no dev.yml target owns and exports: #{unowned.inspect}"
    assert_empty uncarried, "integration targets dev-core does not carry: #{uncarried.inspect}"
    tooled == { xcode: :xcode, wwise: :wwise }
  end

  test "no integration manifest sits in dev's tree: the tooling is dev's own dependencies.rb (dev#911)" do
    Expect
    Dir[File.join(DEPS_DIR, "*_integration", "dependencies.rb")] == []
  end

  test "every declaration DSL verb has a registry entry" do
    Given "the integration symbols the registry knows"
    known = Dev::Deps::Registry::INTEGRATIONS.map(&:symbol)

    When "comparing against the DSL declaration verbs"
    missing = DECLARATION_INTEGRATIONS - known

    Then "every declaration verb resolves to a registry entry"
    assert_empty missing, "declaration integrations missing from the registry: #{missing.join(", ")}"
  end

  test "every entry states what its pins are to dev's policies — its kind — and `kinds` is that table by symbol: the interpreters, the tools under each, the image, and packages for every other (dev#1011)" do
    Given "the table"
    kinds = Dev::Deps::Registry.kinds
    kind = Dev::Deps::IntegrationKind

    Expect "the interpreters, the tools under them and the image are named; every other entry is a package"
    kinds.select { |_, k| k == kind::Interpreter.new }.keys.sort == %i[python ruby]
    kinds.fetch(:bundler) == kind::UnderInterpreter.new(interpreter: :ruby)
    kinds.fetch(:pip) == kind::UnderInterpreter.new(interpreter: :python)
    kinds.fetch(:image) == kind::Image.new
    kinds.reject { |_, k| k.is_a?(kind::Package) }.keys.sort == %i[bundler image pip python ruby]
    kinds.keys.sort == Dev::Deps::Registry::INTEGRATIONS.map(&:symbol).sort
    Dev::Deps::Registry::INTEGRATIONS.all? { |entry| entry.kind == kinds.fetch(entry.symbol) }
  end

  test "a tool under an interpreter names an entry whose kind is Interpreter" do
    Given "the entries under an interpreter"
    under = Dev::Deps::Registry::INTEGRATIONS.map(&:kind).grep(Dev::Deps::IntegrationKind::UnderInterpreter)

    Expect
    under.size == 2
    under.all? { |kind| Dev::Deps::Registry.kinds.fetch(kind.interpreter) == Dev::Deps::IntegrationKind::Interpreter.new }
  end

  test "every host-scoped entry has both a repository and an integration" do
    Given "the host-scoped registry entries"
    host_entries = Dev::Deps::Registry::INTEGRATIONS.select(&:host?)

    When "inspecting their repository and integration"
    incomplete = host_entries.reject { |entry| entry.repository && entry.integration }

    Then "all host entries are fully wired"
    assert_empty incomplete, "host entries missing a repository or integration: #{incomplete.map(&:symbol).join(", ")}"
  end

  test "the registry actually wires luarocks and brew for host install" do
    Given "the registry host symbols"
    host_symbols = Dev::Deps::Registry::INTEGRATIONS.select(&:host?).map(&:symbol)

    When "checking the previously-dormant integrations"
    luarocks_wired = host_symbols.include?(:luarocks)
    brew_wired = host_symbols.include?(:brew)
    bundler_wired = host_symbols.include?(:bundler)

    Then "luarocks, brew, and bundler all install on the host"
    luarocks_wired
    brew_wired
    bundler_wired
  end
end

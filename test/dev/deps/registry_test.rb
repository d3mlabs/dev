# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/registry"
require "dev/deps/integration"
require "dev/deps/brew_integration"
require "dev/deps/bundler_repository"
require "dev/deps/cmake_integration"
require "dev/deps/ghcr_publisher"
require "dev/deps/gh_publisher"
require "dev/deps/rubygems_publisher"
require "dev/deps/xcode_integration"
require "dev/deps/brew_publisher"
require "dev/deps/tap"
require "support/recording_publisher"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Deps::RegistryTest < Minitest::Test
  test "integration_classes maps every installing symbol to its class, aliases included" do
    When "listing the built-in classes"
    classes = Dev::Deps::Registry.integration_classes

    Then "installing types map to their class; an aliased type maps to its target's"
    classes[:brew] == Dev::Deps::BrewIntegration
    classes[:xcode] == Dev::Deps::XcodeIntegration
    classes[:url] == Dev::Deps::CmakeIntegration
    classes[:ruby] == Dev::Deps::BrewIntegration
    classes[:python] == Dev::Deps::BrewIntegration
    classes.values.all? { |klass| klass <= Dev::Deps::Integration }
  end

  test "the interpreters resolve over brew's universe with their own requirement semantics" do
    When "listing the schemes"
    schemes = Dev::Deps::Registry.schemes

    Then "ruby ranges with rubygems requirements over the tap's ruby@ family; python selects a core suffix"
    schemes.fetch(:ruby).is_a?(Dev::Deps::GemScheme)
    schemes.fetch(:python).is_a?(Dev::Deps::BrewScheme)
    Dev::Deps::Registry.repositories(ui: RecordingUi.new, project_root: Pathname("/tmp")).fetch(:ruby).is_a?(Dev::Deps::BrewRepository)
    Dev::Deps::Registry.repositories(ui: RecordingUi.new, project_root: Pathname("/tmp")).fetch(:python).is_a?(Dev::Deps::BrewRepository)
  end

  test "the image entry resolves a floor over the registry and installs nothing: its integration has a say in the lock and no install batch" do
    Given
    entry = Dev::Deps::Registry::INTEGRATIONS.find { |candidate| candidate.symbol == :image }
    arguments = { project_root: Pathname("/tmp"), project_name: "proj", store: Dev::Deps::LocalStore.new, ui: RecordingUi.new }

    Expect "OciRepository, no scheme (the tag is the whole ask), ImageIntegration, no alias — among the integrations, not the host's"
    entry.repository == Dev::Deps::OciRepository
    entry.scheme.nil?
    entry.integration == Dev::Deps::ImageIntegration
    entry.install_alias.nil?
    !entry.host?
    !Dev::Deps::Registry.host_integrations(**arguments).key?(:image)
    Dev::Deps::Registry.integrations(**arguments).fetch(:image).is_a?(Dev::Deps::ImageIntegration)
    Dev::Deps::Registry.integrations(**arguments).keys - Dev::Deps::Registry.host_integrations(**arguments).keys == [:image]
  end

  test "an entry publishes exactly when it names a publisher class, and the channel it contributes is its own name (dev#422)" do
    Given
    silent = Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil)
    steam = Dev::Deps::Registry::Entry.new(symbol: :steam, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil, publisher: RecordingPublisher)

    Expect
    !silent.publishes?
    silent.publisher.nil?
    silent.publisher_needs == []
    steam.publishes?
    steam.publisher == RecordingPublisher
    steam.channel_name == "steam"
  end

  test "ficsit publishes through its own repository class; a lock pinning a mod gets `deploy ficsit` (dev#427)" do
    Given
    ficsit = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :ficsit }

    Expect "the write side is the read side's class, built over the Ui its first-time key is onboarded at (dev#573)"
    ficsit.publisher == Dev::Deps::FicsitRepository
    ficsit.publisher_needs == %i[ui]
    ficsit.channel_name == "ficsit"
    publishers = Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [:ficsit], ui: RecordingUi.new)
    publishers.keys == ["ficsit"]
    publishers.fetch("ficsit").is_a?(Dev::Deps::FicsitRepository)
  end

  test "the built-in store publishers are steam's repository and egs's own class (dev#426)" do
    Given
    by_symbol = Dev::Deps::Registry::INTEGRATIONS.to_h { |entry| [entry.symbol, entry] }

    Expect
    by_symbol[:steam].publisher == Dev::Deps::SteamRepository
    by_symbol[:steam].publisher_needs == %i[ui]
    by_symbol[:egs].publisher == Dev::Deps::EgsPublisher
    by_symbol[:egs].publisher_needs == %i[project_root ui]
    by_symbol[:egs].repository == Dev::Deps::UrlRepository
    by_symbol[:egs].integration == Dev::Deps::EgsIntegration
  end

  test "an entry's channel is the destination's name when that differs from the type's, and only a publishing entry may name one" do
    Given
    gems = Dev::Deps::Registry::Entry.new(symbol: :bundler, repository: Dev::Deps::BundlerRepository, scheme: nil, integration: nil,
      publisher: RecordingPublisher, channel: "rubygems")

    When "a silent entry names a channel"
    Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil, channel: "nowhere")

    Then
    raises Dev::Deps::Registry::ChannelWithoutPublisherError
    gems.channel == "rubygems"
    gems.channel_name == "rubygems"
  end

  test "the built-in write sides (dev#428, #429): gems push to rubygems, an image to ghcr, formulae to the tap, each reached by its own pin and no other" do
    Given
    gems = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :bundler }
    image = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :image }

    Expect "the two entries publish under the store's name; with steam, egs and ficsit (dev#426, #427), the rest are silent"
    gems.publisher == Dev::Deps::RubygemsPublisher
    gems.publisher_needs == %i[project_root]
    gems.channel_name == "rubygems"
    image.publisher == Dev::Deps::GhcrPublisher
    image.publisher_needs == []
    image.channel_name == "ghcr"
    brew = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :brew }
    brew.publisher == Dev::Deps::BrewPublisher
    brew.publisher_needs == %i[project_root taps]
    brew.channel_name == "brew"
    Dev::Deps::Registry::INTEGRATIONS.select(&:publishes?).map(&:symbol) == %i[bundler brew ficsit gh runners steam egs image]
    Dev::Deps::Registry::INTEGRATIONS.select(&:publishes?).map(&:channel_name).uniq.size == Dev::Deps::Registry::INTEGRATIONS.count(&:publishes?)
    Dev::Deps::Registry::INTEGRATIONS.select(&:publishes?).reject { |entry| %i[gh runners].include?(entry.symbol) }
      .all? { |entry| entry.reached_by == Dev::Deps::Registry::Reach::Pin }
  end

  test "runners (dev#1084) deploys a fleet's plan to its hosts and is reached by declaring the channel: the one row the fleet has outside lib/dev/fleet" do
    Given
    runners = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :runners }

    Expect
    runners.publisher == Dev::Fleet::Publisher
    runners.publisher_needs == %i[project_root ui]
    runners.channel_name == "runners"
    runners.reached_by == Dev::Deps::Registry::Reach::Declaration
    runners.integration.nil? && runners.scheme.nil?
    Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [], declared: [], ui: RecordingUi.new) == {}
    Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [], declared: ["runners"], ui: RecordingUi.new).fetch("runners")
      .is_a?(Dev::Fleet::Publisher)
    !Dev::Deps::Registry.publisher_reach.key?("runners")
  end

  test "gh (dev#655) publishes to the project's own releases and is reached by declaring the channel, never by a pin: the destination is every releasing project's" do
    Given
    gh = Dev::Deps::Registry::INTEGRATIONS.find { |entry| entry.symbol == :gh }

    Expect
    gh.publisher == Dev::Deps::GhPublisher
    gh.publisher_needs == %i[project_root]
    gh.channel_name == "gh"
    gh.reached_by == Dev::Deps::Registry::Reach::Declaration
    Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [:gh], ui: RecordingUi.new) == {}
    Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [], declared: ["gh"], ui: RecordingUi.new).keys == ["gh"]
    Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [], declared: ["gh"], ui: RecordingUi.new).fetch("gh").is_a?(Dev::Deps::GhPublisher)
    !Dev::Deps::Registry.publisher_reach.key?("gh")
  end

  test "an entry reached by declaration must have a publisher to reach; by pin, the default, a silent entry is fine" do
    When
    Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil,
      reached_by: Dev::Deps::Registry::Reach::Declaration)

    Then
    raises Dev::Deps::Registry::ReachWithoutPublisherError
    Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil).reached_by ==
      Dev::Deps::Registry::Reach::Pin
  end

  test "publishers over the built-in table: #{pinned.inspect} contributes #{channels.inspect}" do
    When
    publishers = Dev::Deps::Registry.publishers(project_root: Pathname("/project"), pinned:, ui: RecordingUi.new, taps: [Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs")])

    Then
    publishers.keys == channels
    publishers.values.map(&:class) == classes

    Where
    pinned             | channels              | classes
    [:bundler]         | ["rubygems"]          | [Dev::Deps::RubygemsPublisher]
    [:image]           | ["ghcr"]              | [Dev::Deps::GhcrPublisher]
    [:bundler, :image] | ["rubygems", "ghcr"]  | [Dev::Deps::RubygemsPublisher, Dev::Deps::GhcrPublisher]
    [:ficsit]          | ["ficsit"]            | [Dev::Deps::FicsitRepository]
    [:steam]           | ["steam"]             | [Dev::Deps::SteamRepository]
    [:egs]             | ["egs"]               | [Dev::Deps::EgsPublisher]
    [:steam, :egs]     | ["steam", "egs"]      | [Dev::Deps::SteamRepository, Dev::Deps::EgsPublisher]
    [:ruby]            | ["brew"]              | [Dev::Deps::BrewPublisher]
    [:brew]            | ["brew"]              | [Dev::Deps::BrewPublisher]
    [:cmake, :url]     | []                    | []
    []                 | []                    | []
  end

  test "brew (dev#429): a lock reaching it, directly or through ruby, gets the tap publisher; a lock reaching none of the three gets nothing" do
    Given
    taps = [Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs")]

    When
    publishers = Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [:ruby], ui: RecordingUi.new, taps:)

    Then
    publishers.keys == ["brew"]
    publishers["brew"].is_a?(Dev::Deps::BrewPublisher)
    Dev::Deps::Registry.publishers(project_root: Pathname("/tmp"), pinned: [:cmake, :git], ui: RecordingUi.new, taps:) == {}
  end

  test "publisher_reach maps each channel a table ships to by a pin onto the types whose pin reaches it, directly or through an alias (dev#509); a declaration-reached channel has no pin to name" do
    Given "the same table: brew publishes and ruby installs through it; steam publishes; cmake is silent; gh is reached by declaration"
    entries = [
      Dev::Deps::Registry::Entry.new(symbol: :brew, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil,
        publisher: RecordingPublisher, publisher_needs: %i[project_root]),
      Dev::Deps::Registry::Entry.new(symbol: :ruby, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil, install_alias: :brew),
      Dev::Deps::Registry::Entry.new(symbol: :steam, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil, publisher: RecordingPublisher),
      Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil),
      Dev::Deps::Registry::Entry.new(symbol: :gh, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil,
        publisher: RecordingPublisher, reached_by: Dev::Deps::Registry::Reach::Declaration),
    ]

    Expect
    Dev::Deps::Registry.publisher_reach(entries:) == { "brew" => %i[brew ruby], "steam" => %i[steam] }
    Dev::Deps::Registry.publisher_reach == { "rubygems" => %i[bundler], "brew" => %i[brew ruby python], "ficsit" => %i[ficsit], "steam" => %i[steam], "egs" => %i[egs], "ghcr" => %i[image] }
  end

  test "publishers builds one instance per publishing entry the project reaches — by a pin, directly or through an alias, or by declaring the channel — with the kwargs it asks for" do
    Given "a table where brew publishes and ruby installs through it; steam publishes but is not pinned; cmake is pinned but silent; gh is reached by declaration"
    taps = [Dev::Deps::Tap.new(name: "d3mlabs/d3mlabs")]
    entries = [
      Dev::Deps::Registry::Entry.new(symbol: :brew, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil,
        publisher: RecordingPublisher, publisher_needs: %i[project_root taps]),
      Dev::Deps::Registry::Entry.new(symbol: :ruby, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil, install_alias: :brew),
      Dev::Deps::Registry::Entry.new(symbol: :steam, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil, publisher: RecordingPublisher),
      Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil),
      Dev::Deps::Registry::Entry.new(symbol: :gh, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil,
        publisher: RecordingPublisher, reached_by: Dev::Deps::Registry::Reach::Declaration),
    ]

    When
    publishers = Dev::Deps::Registry.publishers(project_root: Pathname("/project"), pinned: pinned, declared: declared, ui: RecordingUi.new, taps:, entries:)

    Then
    publishers.keys == channels
    publishers.values.all? { |publisher| publisher.is_a?(RecordingPublisher) }
    publishers.values.map(&:project_root).compact == (channels.include?("brew") ? [Pathname("/project")] : [])
    publishers.values.map(&:taps).compact == (channels.include?("brew") ? [taps] : [])

    Where
    pinned           | declared          | channels
    [:brew]          | []                | ["brew"]
    [:ruby]          | []                | ["brew"]
    [:ruby, :steam]  | []                | ["brew", "steam"]
    [:cmake]         | []                | []
    []               | []                | []
    [:gh]            | []                | []
    []               | ["gh"]            | ["gh"]
    [:ruby]          | ["gh", "staging"] | ["brew", "gh"]
    []               | ["steam"]         | []
  end

  test "publishers hands the Ui to the write sides that onboard a credential, and only to those (dev#573)" do
    Given "a table where steam asks for the Ui and brew does not"
    ui = RecordingUi.new
    entries = [
      Dev::Deps::Registry::Entry.new(symbol: :brew, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil,
        publisher: RecordingPublisher, publisher_needs: %i[project_root]),
      Dev::Deps::Registry::Entry.new(symbol: :steam, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil,
        publisher: RecordingPublisher, publisher_needs: %i[ui]),
    ]

    When
    publishers = Dev::Deps::Registry.publishers(project_root: Pathname("/project"), pinned: %i[brew steam], ui: ui, entries:)

    Then
    publishers.fetch("steam").ui.equal?(ui)
    publishers.fetch("brew").ui.nil?
  end
end

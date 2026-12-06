# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/project_publishers"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/deps/registry"
require "dev/deps/brew_repository"
require "dev/deps/git_repository"
require "support/recording_publisher"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::ProjectPublishersTest < Minitest::Test
  ENTRIES = [
    Dev::Deps::Registry::Entry.new(symbol: :brew, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil,
      publisher: RecordingPublisher, publisher_needs: %i[project_root taps]),
    Dev::Deps::Registry::Entry.new(symbol: :ruby, repository: Dev::Deps::BrewRepository, scheme: nil, integration: nil, install_alias: :brew),
    Dev::Deps::Registry::Entry.new(symbol: :steam, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil, publisher: RecordingPublisher),
    Dev::Deps::Registry::Entry.new(symbol: :cmake, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil),
    Dev::Deps::Registry::Entry.new(symbol: :gh, repository: Dev::Deps::GitRepository, scheme: nil, integration: nil,
      publisher: RecordingPublisher, reached_by: Dev::Deps::Registry::Reach::Declaration),
  ].freeze

  def pin(name, integration, tap: nil)
    metadata = tap.nil? ? {} : { "tap" => tap }
    Dev::Deps::Dependency.new(name:, integration:, group: :app, version: "1.0", hash: nil, metadata:)
  end

  test "the publishers are the write sides of what deps.lock pins and of the channels dev.yml declares, read once, over the checkout: #{what}" do
    Given "a checkout with that lock"
    root = Pathname(Dir.mktmpdir("project-publishers-"))
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new(pins.map { |name, integration, tap| pin(name, integration, tap:) }))
    publishers = Dev::Cli::ProjectPublishers.new(root:, ui: RecordingUi.new, declared:, entries: ENTRIES)

    When
    contributed = publishers.contributed

    Then
    contributed.keys == channels
    contributed.values.all? { |publisher| publisher.is_a?(RecordingPublisher) }
    contributed.values.map(&:project_root).compact == (channels.include?("brew") ? [root] : [])
    contributed.values.map(&:taps).compact.flatten.map(&:name) == taps
    publishers.contributed.equal?(contributed)

    Cleanup
    FileUtils.rm_rf(root)

    Where
    what                                  | pins                                                                   | declared        | channels          | taps
    "no lock at all"                      | []                                                                     | []              | []                | []
    "a pin reaching no publisher"         | [["boost", :cmake]]                                                    | []              | []                | []
    "a pin through an alias, from a tap"  | [["ruby", :ruby, "d3mlabs/d3mlabs"]]                                   | []              | ["brew"]          | ["d3mlabs/d3mlabs"]
    "two pins of one type, one tap"       | [["ruby", :ruby, "d3mlabs/d3mlabs"], ["brew-thing", :brew, "d3mlabs/d3mlabs"]] | []      | ["brew"]          | ["d3mlabs/d3mlabs"]
    "pins from core and from a tap"       | [["jq", :brew], ["ruby", :ruby, "d3mlabs/d3mlabs"]]                    | []              | ["brew"]          | ["d3mlabs/d3mlabs"]
    "pins from two taps"                  | [["ruby", :ruby, "d3mlabs/d3mlabs"], ["tool", :brew, "acme/tools"]]    | []              | ["brew"]          | ["d3mlabs/d3mlabs", "acme/tools"]
    "pins of two publishers"              | [["steamworks", :steam], ["ruby", :ruby, "d3mlabs/d3mlabs"]]           | []              | ["brew", "steam"] | ["d3mlabs/d3mlabs"]
    "a declared gh channel, no lock"      | []                                                                     | ["gh"]          | ["gh"]            | []
    "a declared gh channel and a pin"     | [["ruby", :ruby, "d3mlabs/d3mlabs"]]                                   | ["gh", "stage"] | ["brew", "gh"]    | ["d3mlabs/d3mlabs"]
    "a declared channel no table ships"   | []                                                                     | ["steam"]       | []                | []
  end

  test "reach is the table's map of channel to the pins that contribute it, independent of the lock (dev#509) and silent on channels reached by declaration" do
    Given "a checkout with no lock"
    root = Pathname(Dir.mktmpdir("project-publishers-"))

    Expect
    Dev::Cli::ProjectPublishers.new(root:, ui: RecordingUi.new, declared: ["gh"], entries: ENTRIES).reach == { "brew" => %i[brew ruby], "steam" => %i[steam] }

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a checkout still carrying the retired build-deps.lock is refused, as every lock read is" do
    Given
    root = Pathname(Dir.mktmpdir("project-publishers-"))
    (root / "build-deps.lock").write("")

    When
    Dev::Cli::ProjectPublishers.new(root:, ui: RecordingUi.new, declared: [], entries: ENTRIES).contributed

    Then
    raises Dev::Deps::LockfileStore::RetiredBuildLockError

    Cleanup
    FileUtils.rm_rf(root)
  end
end

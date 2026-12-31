# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/environment_ref"
require "dev/lifecycle"
require "support/lifecycle_fixtures"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ChannelTest < Minitest::Test
  include LifecycleFixtures

  def pattern(name)
    Dev::Lifecycle::TargetPattern.parse(name, all_declarations)
  end

  def script(command = "./bin/stage", environment: nil)
    Dev::Lifecycle::PublisherSpec::Script.new(command:, environment:)
  end

  def staging
    Dev::Lifecycle::Channel.new(name: "staging", desc: "rsync to the gamebox", accepts: [pattern("cellbound-3d-win64-dev")], publisher: script)
  end

  test "a channel accepts the targets its patterns span, each once, in accept order: the shape of one shipment" do
    Given "a store channel over two depots, one pattern admitting a target the other does too"
    steam = Dev::Lifecycle::Channel.new(
      name: "steam", accepts: [pattern("cellbound-3d-steamworks"), pattern("cellbound-3d-server-release"), pattern("cellbound-3d-server-linux64-release")],
      publisher: script,
    )

    Expect
    steam.targets.map(&:name) == ["cellbound-3d-steamworks-win64-release", "cellbound-3d-server-linux64-release"]
    steam.accepts?(target("cellbound-3d-server-linux64-release"))
    !steam.accepts?(target("cellbound-3d-server-linux64-dev"))
    !steam.accepts?(target("cellbound-3d-win64-dev"))
    steam.desc == "(no description)"
    steam.to_s == "steam"
  end

  test "a pattern leaving the config open spans every platform but names one config: #{written} ships #{shipped.inspect}" do
    Expect
    Dev::Lifecycle::Channel.new(name: "mirror", accepts: [pattern(written)], publisher: script).targets.map(&:name) == shipped

    Where
    written                                  | shipped
    "cellbound-3d-release"                   | ["cellbound-3d-win64-release", "cellbound-3d-linux64-release"]
    "cellbound-3d-win64-dev"                 | ["cellbound-3d-win64-dev"]
    "cellbound-3d-steamworks"                | ["cellbound-3d-steamworks-win64-release"]
    "rspock"                                 | ["rspock"]
  end

  test "a pattern that leaves the config open on a declaration with several is refused at load, naming what to write (dev#754)" do
    When
    Dev::Lifecycle::Channel.new(name: "mirror", accepts: [pattern("cellbound-3d-steamworks"), pattern("cellbound-3d-linux64")], publisher: script)

    Then "a shipment is decided once, in dev.yml: nothing at deploy time picks a config"
    e = raises Dev::Lifecycle::Channel::ConfigNotNamedError
    e.message == "channel 'mirror': `targets:` entry 'cellbound-3d-linux64' spans dev and release — a channel's target names its config " \
      "(cellbound-3d-linux64-dev, cellbound-3d-linux64-release)"
  end

  test "a channel accepting nothing is refused by name" do
    When
    Dev::Lifecycle::Channel.new(name: "void", accepts: [], publisher: script)

    Then
    e = raises Dev::Lifecycle::Channel::EmptyAcceptSetError
    e.message == "channel 'void': `targets:` lists no target — name the targets it accepts"
  end

  test "channels and script publisher declarations compare by value; the declaration renders as its run: line" do
    Given
    host = Dev::EnvironmentRef::Host.new

    Expect
    staging == staging
    staging.eql?(staging)
    staging.hash == staging.hash
    staging != Dev::Lifecycle::Channel.new(name: "staging", desc: "rsync to the gamebox", accepts: [pattern("cellbound-3d-win64-dev")], publisher: script("./bin/other"))
    script("./bin/stage", environment: host) == script("./bin/stage", environment: host)
    script("./bin/stage", environment: host) != script("./bin/stage")
    script("./bin/stage", environment: host).hash == script("./bin/stage", environment: host).hash
    script.to_s == "run: ./bin/stage"
    script.environment.nil?
  end

  test "a channel carries its publisher's options verbatim, empty unless declared, and they take part in equality (dev#426)" do
    Given
    integration = Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam")
    plain = Dev::Lifecycle::Channel.new(name: "steam", accepts: [pattern("cellbound-3d-win64-dev")], publisher: integration)
    configured = Dev::Lifecycle::Channel.new(name: "steam", accepts: [pattern("cellbound-3d-win64-dev")], publisher: integration, options: { "app" => 480 })

    Expect
    plain.options == {}
    configured.options == { "app" => 480 }
    configured == Dev::Lifecycle::Channel.new(name: "steam", accepts: [pattern("cellbound-3d-win64-dev")], publisher: integration, options: { "app" => 480 })
    configured.hash == Dev::Lifecycle::Channel.new(name: "steam", accepts: [pattern("cellbound-3d-win64-dev")], publisher: integration, options: { "app" => 480 }).hash
    plain != configured
  end

  test "with_options is the same channel with options laid over dev.yml's — a flag's value winning over the declaration's — the original untouched" do
    Given
    integration = Dev::Lifecycle::PublisherSpec::Integration.new(name: "runners")
    declared = Dev::Lifecycle::Channel.new(name: "runners", accepts: [pattern("rspock")], publisher: integration, options: { "wait" => "5m", "other" => 1 }, desc: "the hosts")

    When
    given = declared.with_options({ "wait" => "2h" })

    Then
    given.options == { "wait" => "2h", "other" => 1 }
    given.name == "runners" && given.accepts == declared.accepts && given.publisher == integration && given.desc == "the hosts"
    declared.options == { "wait" => "5m", "other" => 1 }
    declared.with_options({}) == declared
  end
end

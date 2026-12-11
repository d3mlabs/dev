# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/channel_binder"
require "dev/lifecycle"
require "support/lifecycle_fixtures"
require "support/recording_publisher"

transform!(RSpock::AST::Transformation)
class Dev::Cli::ChannelBinderTest < Minitest::Test
  include LifecycleFixtures

  SCRIPT = Dev::Lifecycle::PublisherSpec::Script
  INTEGRATION = Dev::Lifecycle::PublisherSpec::Integration
  KIND = Dev::Lifecycle::ArtifactKind

  def channel(name, publisher, pattern = "cellbound-3d-dev")
    Dev::Lifecycle::Channel.new(name:, desc: name, accepts: [Dev::Lifecycle::TargetPattern.parse(pattern, all_declarations)], publisher:)
  end

  REACH = { "steam" => %i[steam], "brew" => %i[brew ruby] }.freeze

  def binder(*contributed, reach: REACH)
    Dev::Cli::ChannelBinder.new(publishers: contributed.to_h { |name| [name, RecordingPublisher.new] }, reach:)
  end

  test "a declared channel without run: configures the lock's publisher of its name: its targets: stay, the protocol is the integration's" do
    Given
    steam = channel("steam", INTEGRATION.new(name: "steam"), "cellbound-3d-steamworks")

    When
    bound = binder("steam").bind({ "steam" => steam })

    Then
    bound == { "steam" => steam }
  end

  test "a declared channel with run: replaces the lock's publisher of its name: the script is the protocol" do
    Given
    steam = channel("steam", SCRIPT.new(command: "./bin/steam-upload"))

    When
    bound = binder("steam").bind({ "steam" => steam })

    Then
    bound == { "steam" => steam }
  end

  test "a publisher the lock contributes that the project does not declare is no channel: channels are declared (dev#552)" do
    Given
    staging = channel("staging", SCRIPT.new(command: "./bin/stage"))

    When
    bound = binder("steam", "brew").bind({ "staging" => staging })

    Then "the declared set, as declared"
    bound == { "staging" => staging }
  end

  test "the offer is every publisher the lock contributes that the project does not declare, in registry order — the footer's and the refusal's list" do
    Given
    staging = channel("staging", SCRIPT.new(command: "./bin/stage"))
    steam = channel("steam", INTEGRATION.new(name: "steam"), "cellbound-3d-steamworks")

    Expect
    binder("steam", "brew").offered({ "staging" => staging }) == ["steam", "brew"]
    binder("steam", "brew").offered({ "staging" => staging, "steam" => steam }) == ["brew"]
    binder("steam", "brew").offered({ "steam" => steam, "brew" => channel("brew", INTEGRATION.new(name: "brew")) }) == []
    binder.offered({}) == []
  end

  test "no channels on either side is no channels" do
    Expect
    binder.bind({}) == {}
  end

  test "a declared channel with neither run: nor a contributed publisher of its name binds with a fault that says why and what to do, and nothing else is refused (dev#509): #{what}" do
    Given
    channel = channel(name, INTEGRATION.new(name: name))

    When
    bound = binder(*contributed, reach:).bind({ name => channel })
    faults = binder(*contributed, reach:).faults({ name => channel })

    Then "the channel is in the set as declared; the fault is its reason, the summary its cause"
    bound.fetch(name).equal?(channel)
    faults.keys == [name]
    faults.fetch(name).summary == summary
    faults.fetch(name).message == "channel 'deploy #{name}' has no protocol: it declares no `run:` and #{summary} — #{fix}, " \
      "or declare `run:` (a script shipping `$DEV_ARTIFACT`)"

    Where
    what                                        | name    | contributed | reach  | summary                                   | fix
    "this dev ships no such publisher"          | "brew"  | []          | {}     | "this dev ships no `brew` publisher"      | "`dev up` once a release ships it"
    "this dev ships it, the lock pins no type"  | "brew"  | []          | REACH  | "deps.lock pins none of `brew`, `ruby`"   | "depend on one in dependencies.rb and `dev deps update`"
    "same, other publishers contributed"        | "steam" | ["brew"]    | REACH  | "deps.lock pins no `steam`"               | "depend on one in dependencies.rb and `dev deps update`"
  end

  test "a declared channel whose packager produces what its publisher does not take binds with a fault at load, not at the first deploy (dev#552): #{what}" do
    Given "a gem-taking publisher the lock contributes, and a channel over a target packaged as #{packager}"
    declaration = Dev::Lifecycle::TargetDeclaration.new(name: "rspock", desc: "The gem", packager:)
    rubygems = Dev::Lifecycle::Channel.new(
      name: "rubygems", desc: "rubygems", publisher: INTEGRATION.new(name: "rubygems"),
      accepts: [Dev::Lifecycle::TargetPattern.parse("rspock", [declaration])],
    )
    binder = Dev::Cli::ChannelBinder.new(publishers: { "rubygems" => RecordingPublisher.new(takes: [KIND::Gem]) }, reach: REACH)

    When
    faults = binder.faults({ "rubygems" => rubygems })

    Then
    faults.keys == (fault ? ["rubygems"] : [])
    !fault || faults.fetch("rubygems").summary == "rspock packages #{produced}, rubygems takes gem"
    !fault || faults.fetch("rubygems").message == "channel 'deploy rubygems' takes gem (.gem); " \
      "its target rspock packages #{produced} (`packager: #{packager}`) — declare `packager: rubygem` on the target, " \
      "or `packager: { as-is: { kind: gem } }` when the build already writes a gem"

    Where
    what                             | packager                                        | fault | produced
    "archive to a gem channel"       | Dev::Lifecycle::PackagerSpec::Archive.new       | true  | "an archive"
    "rubygem to a gem channel"       | Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock") | false | nil
    "as-is declaring gem"            | Dev::Lifecycle::PackagerSpec::AsIs.new(kind: KIND::Gem) | false | nil
    "as-is declaring image"          | Dev::Lifecycle::PackagerSpec::AsIs.new(kind: KIND::Image) | true | "an image"
    "a bare as-is: unknown at load"  | Dev::Lifecycle::PackagerSpec::AsIs.new | false | nil
    "a script: unknown at load"      | Dev::Lifecycle::PackagerSpec::Script.new(command: "./bin/p") | false | nil
  end

  test "a publisher that takes anything, and a script protocol, have no contract to break" do
    Given
    declaration = Dev::Lifecycle::TargetDeclaration.new(name: "rspock", desc: "The gem")
    accepts = [Dev::Lifecycle::TargetPattern.parse("rspock", [declaration])]
    gh = Dev::Lifecycle::Channel.new(name: "gh", desc: "gh", publisher: INTEGRATION.new(name: "gh"), accepts:)
    staging = Dev::Lifecycle::Channel.new(name: "staging", desc: "staging", publisher: SCRIPT.new(command: "./bin/stage"), accepts:)
    binder = Dev::Cli::ChannelBinder.new(publishers: { "gh" => RecordingPublisher.new }, reach: REACH)

    Expect
    binder.faults({ "gh" => gh, "staging" => staging }) == {}
  end

  test "channels with a protocol have no fault" do
    Given
    steam = channel("steam", INTEGRATION.new(name: "steam"))
    staging = channel("staging", SCRIPT.new(command: "./bin/stage"))

    Expect
    binder("steam").faults({ "steam" => steam, "staging" => staging }) == {}
  end
end

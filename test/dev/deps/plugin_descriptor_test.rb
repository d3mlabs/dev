# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/ficsit_peer"
require "dev/deps/plugin_descriptor"
require "dev/deps/requirement"
require "fileutils"
require "json"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::PluginDescriptorTest < Minitest::Test
  SML = Dev::Deps::FicsitPeer.new(mod_reference: "SML", requirement: Dev::Deps::Requirement::Caret.new(version: "3.11.1"))
  AREA_ACTIONS = Dev::Deps::FicsitPeer.new(mod_reference: "AreaActions", requirement: Dev::Deps::Requirement::Caret.new(version: "2.5.0"))

  # snappy's descriptor as the project writes it: SML referenced for the
  # engine, a hand-written range on it, an engine plugin beside.
  SNAPPY = {
    "FileVersion" => 3, "Version" => 1, "SemVersion" => "1.2.0", "FriendlyName" => "Snappy",
    "Plugins" => [
      { "Name" => "SML", "Enabled" => true, "SemVersion" => "^3.10.0", "BasePlugin" => false },
      { "Name" => "EnhancedInput", "Enabled" => true },
    ],
  }.freeze

  def setup
    @root = Pathname(Dir.mktmpdir("plugin-descriptor-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def write(document, name: "Snappy.uplugin")
    path = @root / name
    path.write(document.is_a?(String) ? document : JSON.pretty_generate(document))
    path
  end

  test "read parses the .uplugin; its Plugins are the references as written, none when the key is absent" do
    Expect
    Dev::Deps::PluginDescriptor.read(write(SNAPPY)).references == SNAPPY["Plugins"]
    Dev::Deps::PluginDescriptor.read(write({ "SemVersion" => "1.0.0" })).references == []
  end

  test "declaring the peers gives a referenced mod the lock's range, keeping its other keys, adds an unreferenced one enabled, and leaves the rest alone" do
    Given
    descriptor = Dev::Deps::PluginDescriptor.read(write(SNAPPY))

    When
    declared = descriptor.declaring([SML, AREA_ACTIONS])
    declared.write(@root / "declared.uplugin")

    Then "the written file is the document with the references declared, in order; the descriptor read is unchanged"
    JSON.parse((@root / "declared.uplugin").read) == {
      "FileVersion" => 3, "Version" => 1, "SemVersion" => "1.2.0", "FriendlyName" => "Snappy",
      "Plugins" => [
        { "Name" => "SML", "Enabled" => true, "SemVersion" => "^3.11.1", "BasePlugin" => false },
        { "Name" => "EnhancedInput", "Enabled" => true },
        { "Name" => "AreaActions", "Enabled" => true, "SemVersion" => "^2.5.0" },
      ],
    }
    descriptor.references == SNAPPY["Plugins"]
  end

  test "a descriptor without a Plugins key gets one when a peer is declared" do
    Expect
    Dev::Deps::PluginDescriptor.read(write({ "SemVersion" => "1.0.0" })).declaring([SML]).references ==
      [{ "Name" => "SML", "Enabled" => true, "SemVersion" => "^3.11.1" }]
  end

  test "declaring no peer changes nothing" do
    Expect
    Dev::Deps::PluginDescriptor.read(write(SNAPPY)).declaring([]).references == SNAPPY["Plugins"]
  end

  test "a file that is not a descriptor is refused naming the file: #{why}" do
    When
    Dev::Deps::PluginDescriptor.read(write(content))

    Then
    e = raises Dev::Deps::PluginDescriptor::MalformedDescriptorError
    e.message.start_with?("#{@root}/Snappy.uplugin: ")
    e.message.include?(reason)

    Where
    why                         | content                | reason
    "not JSON"                  | "{ not json"           | "line 1 column 3"
    "a list, not an object"     | "[]"                   | "expected a JSON object"
    "Plugins not a list"        | '{"Plugins": "SML"}'   | "Plugins: expected a list"
    "a reference not an object" | '{"Plugins": ["SML"]}' | 'Plugins: expected a list of objects, found "SML"'
  end
end

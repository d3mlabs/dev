# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/catalogue"
require "fileutils"
require "pathname"
require "tmpdir"
require "yaml"

transform!(RSpock::AST::Transformation)
class Dev::Agent::CatalogueTest < Minitest::Test
  # Every shipped row, as `dev` reads it on a host with the deployment's
  # provider named.
  test "the shipped catalogue parses whole: every entry is a provider with a command, an install line, and an auth env or an explicit none" do
    Given
    catalogue = Dev::Agent::Catalogue.new
    rows = YAML.safe_load(Dev::Agent::Catalogue::SHIPPED_PATH.read)

    When
    providers = catalogue.names.map { |name| catalogue.fetch(name) }

    Then "the well-known ACP agents, each complete"
    catalogue.names.size >= 5
    providers.all? { |provider| provider.command.any? && !provider.install.empty? }
    rows.values.all? { |row| row.key?("auth") && row.key?("extensions") }
  end

  test "a custom row joins the shipped ones, and one with a shipped name replaces that entry" do
    Given "a shipped catalogue of two rows, a custom third, and a custom override of the first"
    dir = Dir.mktmpdir("agent-catalogue-")
    path = write_catalogue(dir, "one:\n  command: [one]\n  install: i1\ntwo:\n  command: [two]\n  install: i2\n")
    custom = { "three" => { "command" => ["three"], "install" => "i3" }, "one" => { "command" => ["one-custom"], "install" => "i1c" } }

    When
    catalogue = Dev::Agent::Catalogue.new(path: path, custom: custom)

    Then
    catalogue.names.sort == %w[one three two]
    catalogue.fetch("three").command == ["three"]
    catalogue.fetch("one").command == ["one-custom"]
    catalogue.fetch("two").install == "i2"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an unknown name refuses, listing the catalogue and the two ways to name a provider" do
    Given
    dir = Dir.mktmpdir("agent-catalogue-")
    catalogue = Dev::Agent::Catalogue.new(path: write_catalogue(dir, "one:\n  command: [one]\n  install: i1\n"))

    When
    catalogue.fetch("nope")

    Then
    error = raises Dev::Agent::Catalogue::UnknownProviderError
    error.message.include?("'nope'")
    error.message.include?("(one)")
    error.message.include?("agent.providers.nope")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a malformed row surfaces as the provider's error when fetched, not when the catalogue loads" do
    Given
    dir = Dir.mktmpdir("agent-catalogue-")
    catalogue = Dev::Agent::Catalogue.new(path: write_catalogue(dir, "broken:\n  install: i\n"))

    When
    catalogue.fetch("broken")

    Then
    raises Dev::Agent::Provider::MalformedProviderError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a missing or empty shipped file is an empty catalogue: the custom rows alone" do
    Given
    absent_dir = Dir.mktmpdir("agent-catalogue-")
    empty_dir = Dir.mktmpdir("agent-catalogue-")

    Expect
    Dev::Agent::Catalogue.new(path: Pathname(absent_dir) / "none.yml", custom: { "c" => {} }).names == ["c"]
    Dev::Agent::Catalogue.new(path: write_catalogue(empty_dir, "")).names == []

    Cleanup
    FileUtils.rm_rf([absent_dir, empty_dir])
  end

  private

  # A catalogue file of the given content under the caller's dir.
  def write_catalogue(dir, content)
    path = Pathname(dir) / "agent-providers.yml"
    path.write(content)
    path
  end
end

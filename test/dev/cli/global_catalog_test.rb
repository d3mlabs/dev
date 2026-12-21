# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/global_catalog"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::Cli::GlobalCatalogTest < Minitest::Test
  include SorbetHelper

  test "the catalog names exactly the global builtins" do
    Given "a catalog over stand-in accessors"
    catalog = build_catalog

    Expect "the ten global nouns, each a Command"
    catalog.commands.keys.sort == %w[agent cd clone config cred engine learnings plan skills version]
    catalog.commands.values.all? { |command| command.is_a?(Dev::Cli::Command) }
  end

  test "the tree is built once: dispatch and listing see the same instances" do
    Given "a catalog"
    catalog = build_catalog

    Expect "repeated reads return the same frozen hash"
    catalog.commands.equal?(catalog.commands)
    catalog.commands.frozen?
  end

  test "the injected accessors are the ones the leaves call" do
    Given "a catalog over an expecting cd accessor"
    cd = typed_mock(Dev::Cd::Accessor)
    catalog = build_catalog(cd_accessor: cd)
    command = catalog.commands.fetch("cd")

    When "calling the cd leaf"
    command.call(args: parsed_args(command, ["--resolve", "dev"]), context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then "the accessor was asked to resolve the query"
    1 * cd.resolve("dev", out: $stdout, err: $stderr)
  end

  test "cred has a get leaf and a set leaf over the one credential accessor" do
    Given "a catalog over an expecting credential accessor"
    cred = typed_mock(Dev::CredentialAccessor)
    catalog = build_catalog(cred_accessor: cred)
    group = catalog.commands.fetch("cred")
    ui = typed_mock(Dev::Ui)

    When "calling both leaves"
    get = group.children.fetch("get")
    set = group.children.fetch("set")
    get.call(args: parsed_args(get, ["wwise", "token"]), context: Dev::Cli::ExecutionContext.new(ui: ui))
    set.call(args: parsed_args(set, ["wwise", "token"]), context: Dev::Cli::ExecutionContext.new(ui: ui))

    Then "each reached its verb on the same accessor"
    1 * cred.get(["wwise", "token"], ui: ui, out: anything)
    1 * cred.set(["wwise", "token"], input: $stdin, ui: ui)
  end

  private

  def build_catalog(**accessors)
    defaults = {
      agent_accessor: typed_mock(Dev::Agent::Accessor),
      cd_accessor: typed_mock(Dev::Cd::Accessor),
      clone_accessor: typed_mock(Dev::Clone::Accessor),
      config_accessor: typed_mock(Dev::ConfigAccessor),
      cred_accessor: typed_mock(Dev::CredentialAccessor),
    }
    Dev::Cli::GlobalCatalog.new(out: StringIO.new, **defaults.merge(accessors))
  end
end

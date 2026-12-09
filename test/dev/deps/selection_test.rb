# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/selection"
require "dev/deps/demand"
require "dev/deps/dependency"
require "dev/deps/package_id"

transform!(RSpock::AST::Transformation)
class Dev::Deps::SelectionTest < Minitest::Test
  def dep(name, group:, integration: :brew)
    Dev::Deps::Dependency.new(name: name, integration: integration, group: group, version: "1", hash: nil, metadata: {})
  end

  test "ALL covers every pin and says so with no words" do
    Expect
    Dev::Deps::Selection::ALL.covers?(dep("x", group: :app))
    Dev::Deps::Selection::ALL.covers?(dep("y", group: :test, integration: :image))
    Dev::Deps::Selection::ALL.argv == []
    !Dev::Deps::Selection::ALL.narrowed?
  end

  test "#{what}: covers #{covered} and not #{uncovered}" do
    Given
    selection = Dev::Deps::Selection.new(groups:, except:, integration_types:)

    Expect
    covered.all? { |g, i| selection.covers?(dep("p", group: g, integration: i)) }
    uncovered.none? { |g, i| selection.covers?(dep("p", group: g, integration: i)) }
    selection.narrowed?

    Where
    what                     | groups   | except | integration_types | covered                            | uncovered
    "only these groups"      | [:build] | []     | nil               | [[:build, :brew], [:build, :gh]]   | [[:app, :brew], [:test, :brew]]
    "all but a group"        | nil      | [:app] | nil               | [[:build, :brew], [:test, :image]] | [[:app, :brew], [:app, :image]]
    "only an integration"    | nil      | []     | [:brew]           | [[:app, :brew], [:test, :brew]]    | [[:app, :gh], [:app, :image]]
    "groups and integration" | [:test]  | []     | [:brew]           | [[:test, :brew]]                   | [[:test, :gh], [:app, :brew]]
  end

  test "targets narrow the ask to what they demand: a demanded group, an image pin by identity; a named group joins; except still wins" do
    Given
    image = Dev::Deps::PackageId.new(integration: :image, name: "snappy-linux")
    demand = Dev::Deps::Demand.new(groups: { test: [], build: [] }, pins: [image])

    When
    alone = Dev::Deps::Selection.new(targets: ["snappy-tests"], demand:)
    with_group = Dev::Deps::Selection.new(targets: ["snappy-tests"], demand:, groups: [:style])
    excepted = Dev::Deps::Selection.new(targets: ["snappy-tests"], demand:, except: [:build])

    Then
    alone.covers?(dep("rake", group: :test))
    alone.covers?(dep("snappy-linux", group: :project, integration: :image))
    !alone.covers?(dep("rake", group: :project))
    !alone.covers?(dep("rubocop", group: :style))
    with_group.covers?(dep("rubocop", group: :style))
    with_group.covers?(dep("rake", group: :test))
    !excepted.covers?(dep("cmake", group: :build))
    excepted.covers?(dep("rake", group: :test))
    alone.narrowed?
  end

  test "argv restates the selection as the install's flags, in the flags' order; a target by its word, never its demand" do
    Expect
    Dev::Deps::Selection.new(groups: [:build, :test], except: [:app], integration_types: [:brew], pinned_taps: true).argv ==
      ["--group", "build", "--group", "test", "--except", "app", "--integration", "brew", "--pinned-taps"]
    Dev::Deps::Selection.new(except: [:app]).argv == ["--except", "app"]
    Dev::Deps::Selection.new(targets: ["snappy-tests", "snappy-format"], demand: Dev::Deps::Demand.new(groups: { test: [] })).argv ==
      ["--target", "snappy-tests", "--target", "snappy-format"]
  end
end

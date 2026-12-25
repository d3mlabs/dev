# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/github_repository_visibility"
require "dev/runner_registry"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::GithubRepositoryVisibilityTest < Minitest::Test
  include SorbetHelper

  def repository(visibility)
    Dev::RunnerRegistry::Repository.new(id: 7, full_name: "d3mlabs/dev", visibility: visibility)
  end

  test "a repo is public when GitHub records it #{visibility}: #{expected}" do
    Given
    registry = typed_mock(Dev::RunnerRegistry)

    When
    answer = Dev::Fleet::GithubRepositoryVisibility.new(registry: registry).public?("d3mlabs/dev")

    Then
    1 * registry.repository("d3mlabs/dev") >> repository(visibility)
    answer == expected

    Where
    visibility | expected
    "public"   | true
    "private"  | false
    "internal" | false
  end

  test "a repo GitHub cannot read surfaces as the registry's refusal" do
    Given
    registry = typed_mock(Dev::RunnerRegistry)

    When
    Dev::Fleet::GithubRepositoryVisibility.new(registry: registry).public?("d3mlabs/gone")

    Then
    1 * registry.repository("d3mlabs/gone") >> raises(Dev::RunnerRegistry::QueryError, "could not read d3mlabs/gone: HTTP 404")
    e = raises(Dev::RunnerRegistry::QueryError)
    e.message == "could not read d3mlabs/gone: HTTP 404"
  end
end

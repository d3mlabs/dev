# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/pinned_project"
require "dev/lifecycle/series"
require "dev/version"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PinnedProjectTest < Minitest::Test
  test "a pinned project's series is its version's major: #{version} → #{series}" do
    Expect
    Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: version).series == Dev::Lifecycle::Series.of_tag(series)

    Where
    version       | series
    "1.3.0"       | "v1"
    "0.9.52"      | "v0"
    "2.0.0-rc.1"  | "v2"
  end

  test "a project pinned at something that is not a version belongs to no series" do
    When
    Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "main").series

    Then
    e = raises(Dev::Fleet::PinnedProject::NoSeriesError)
    e.message == "ai-flow is pinned at \"main\", which is not a version — a workflow's ref is the series tag (v<major>) of the " \
      "project's pinned version, and \"main\" belongs to no series"
  end

  test "the running dev is d3mlabs/dev at the version handed in — this dev's by default" do
    Expect
    Dev::Fleet::PinnedProject.running_dev(version: "1.2.3") == Dev::Fleet::PinnedProject.new(name: "dev", repo: "d3mlabs/dev", version: "1.2.3")
    Dev::Fleet::PinnedProject.running_dev == Dev::Fleet::PinnedProject.new(name: "dev", repo: "d3mlabs/dev", version: Dev::Version.current)
  end

  test "two pins of one project at one version are one" do
    Expect
    Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.3.0") ==
      Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.3.0")
    Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.3.0") !=
      Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.4.0")
  end
end

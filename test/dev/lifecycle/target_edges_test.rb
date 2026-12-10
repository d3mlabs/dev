# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::TargetEdgesTest < Minitest::Test
  LINUX = Dev::EnvironmentRef::Image.new(name: "cellbound-3d-linux")
  HOST = Dev::EnvironmentRef::Host.new

  test "an edge set left out is no edges at all: no environment, nothing consumed, exported, built on or carried" do
    Given
    edges = Dev::Lifecycle::TargetEdges.new

    Expect
    edges.environment.nil?
    edges.deps == []
    edges.exports == []
    edges.depends_on == []
    edges.carries == []
    edges.lists == { "deps" => [], "exports" => [], "depends_on" => [], "carries" => [] }
  end

  test "edge sets are values: equal by environment, deps, exports and depends_on" do
    Given
    edges = Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build, :project], exports: [:project], depends_on: ["app-win64"])

    Expect
    edges == Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build, :project], exports: [:project], depends_on: ["app-win64"])
    edges.hash == Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build, :project], exports: [:project], depends_on: ["app-win64"]).hash
    edges != Dev::Lifecycle::TargetEdges.new(environment: HOST, deps: [:build, :project], exports: [:project], depends_on: ["app-win64"])
    edges != Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build], exports: [:project], depends_on: ["app-win64"])
    edges != Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build, :project], exports: [], depends_on: ["app-win64"])
    edges != Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build, :project], exports: [:project])
    { edges => 1 }.key?(Dev::Lifecycle::TargetEdges.new(environment: LINUX, deps: [:build, :project], exports: [:project], depends_on: ["app-win64"]))
  end
end

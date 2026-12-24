# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/build_container"
require "dev/plan/worktree_toolchain"
require "fileutils"
require "pathname"
require "stringio"
require "support/fake_container_engine"
require "support/recording_ui"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class WorktreeToolchainTest < Minitest::Test
  # `dev up` in a worktree stands a build container on it (a containerized
  # project's `up` runs inside one), keyed by the worktree's path. The
  # worktree goes once the pass's mark is on GitHub; its container would
  # otherwise outlive it, idle, until something reaps it by hand.
  test "uninstall removes the containers dev stood on the worktree, by its workspace label: #{what}" do
    Given "an engine listing #{listed.inspect} for the worktree"
    dir = Pathname(Dir.mktmpdir)
    engine = FakeContainerEngine.new(capture_result: ->(args) { args.first == "ps" ? listed : "" })
    containers = Dev::BuildContainer.new(engine: engine, ui: RecordingUi.new)
    toolchain = Dev::Plan::WorktreeToolchain.new(dev: ["false"], err: StringIO.new, containers: containers)

    When
    removed = toolchain.uninstall(dir)

    Then
    removed == expected
    engine.captures.first == ["ps", "-a", "--filter", "label=dev.workspace=#{Dev::BuildContainer.workspace_id(dir)}", "--format", "{{.Names}}\t{{.State}}"]
    engine.runs.select { |args| args.first == "rm" } == expected.map { |name| ["rm", "-f", name] }

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    what                  | listed                                              | expected
    "one running"         | "dev-demo-abc-1\trunning\n"                         | ["dev-demo-abc-1"]
    "two, one stopped"    | "dev-demo-abc-1\trunning\ndev-demo-abc-2\texited\n" | ["dev-demo-abc-1", "dev-demo-abc-2"]
    "none (or no engine)" | ""                                                  | []
  end
end

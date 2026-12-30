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
  def setup
    @dir = Pathname(Dir.mktmpdir("worktree-toolchain-"))
    @worktree = @dir / "worktree"
    @worktree.mkpath
    @err = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  # A `dev` standing in for the toolchain's: `up` records where it ran and
  # what reached it on the environment, prints `says`, and exits `status`.
  def fake_dev(says: "", status: 0)
    (@dir / "up.says").write(says)
    script = @dir / "dev"
    script.write(<<~SH)
      #!/bin/sh
      pwd -P > "#{@dir}/up.cwd"
      printf '%s\\n' "$*" > "#{@dir}/up.argv"
      printf '%s\\n' "${__shadowenv_data-unset}" > "#{@dir}/up.shadowenv"
      cat "#{@dir}/up.says"
      exit #{status}
    SH
    script.chmod(0o755)
    [script.to_s]
  end

  def toolchain(dev)
    Dev::Plan::WorktreeToolchain.new(dev: dev, err: @err, containers: Dev::BuildContainer.new(engine: FakeContainerEngine.new, ui: RecordingUi.new))
  end

  test "install runs `dev up` in a worktree carrying a dev.yml, the harness's shadowenv record scrubbed, its output on err, and answers that it ran" do
    Given
    (@worktree / "dev.yml").write("name: demo\n")

    When
    ran = toolchain(fake_dev(says: "converged\n")).install(@worktree)

    Then
    ran
    (@dir / "up.cwd").read.chomp == @worktree.realpath.to_s
    (@dir / "up.argv").read == "up\n"
    (@dir / "up.shadowenv").read == "unset\n"
    @err.string == "converged\n"
  end

  test "install in a worktree without a dev.yml runs nothing and answers that it did not" do
    Expect
    !toolchain(fake_dev).install(@worktree)
    !(@dir / "up.cwd").exist?
    @err.string == ""
  end

  test "an `up` that fails is the typed refusal, naming the worktree, the exit status and up's last lines" do
    Given
    (@worktree / "dev.yml").write("name: demo\n")
    said = (1..25).map { |line| "line #{line}\n" }.join

    When
    toolchain(fake_dev(says: said, status: 3)).install(@worktree)

    Then
    error = raises(Dev::Plan::WorktreeToolchain::SetupFailedError)
    error.message.start_with?("`dev up` failed in #{@worktree} (exit 3) — the worktree cannot run the suite:\nline 6\n")
    error.message.end_with?("\nline 25")
    @err.string.start_with?("line 1\n")
  end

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

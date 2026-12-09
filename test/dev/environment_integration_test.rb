# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev"
require "dev/build_container"
require "dev/container_github_token"
require "dev/deps"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/environment_image"
require "dev/host_environment"
require "dev/cli/host_rule"
require "dev/project_container"
require "dev/cli/runner"
require "support/fake_container_engine"
require "support/scripted_remote"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"
require "yaml"

# dev#307's and dev#409's done-whens, through the composition root: a
# checkout whose lock pins two images and whose dev.yml places each command
# by name with `environment:`, bound against the lock at load. The process
# boundaries are faked — the engine (the image is "found locally", so no
# registry is reached), the exec — and everything between dev.yml and the
# argv dev would exec is real.
transform!(RSpock::AST::Transformation)
class EnvironmentIntegrationTest < Minitest::Test
  include SorbetHelper

  COMMANDS = {
    "build" => { "run" => "./bin/build.sh", "environment" => "snappy-linux", "desc" => "Build the game" },
    "test-server" => { "run" => "./bin/test-server.sh", "environment" => "snappy-server", "desc" => "Test the server" },
    "editor" => { "run" => "./bin/editor.sh", "environment" => "host", "desc" => "Open the editor" },
  }.freeze

  def setup
    @original_cwd = Dir.pwd
    @root = Pathname(Dir.mktmpdir("environment-fixture"))
    # A workstation: the fixture is never `dev up`'d, and in CI the
    # staleness guard turns that into an exit(1), which the tests below
    # that do not expect an exit would fail on.
    @original_ci = ENV.fetch("CI", nil)
    ENV.delete("CI")
    # Every docker call succeeds (the image is found locally) except the
    # persistent container's existence probe, so a persisted image creates
    # its container and the test can see the shape it was created with.
    @engine = FakeContainerEngine.new(&method(:docker_succeeds?))
    @stderr = StringIO.new
    @original_stderr = $stderr
    $stderr = @stderr
  end

  def teardown
    $stderr = @original_stderr
    ENV["CI"] = @original_ci if @original_ci
    Dir.chdir(@original_cwd)
    FileUtils.rm_rf(@root)
    super
  end

  test "a fixture with two image blocks runs dev build in one and dev test-server in the other" do
    Given "two pinned images, the server's persisted with a volume"
    linux, server = lock(
      image_pin("snappy-linux"),
      image_pin("snappy-server", "persist" => true, "volumes" => ["/e:/ue"]),
    )
    runner = runner(COMMANDS)

    When "each command is run"
    statuses = [exec!(runner, ["build"]), exec!(runner, ["test-server"])]
    created = @engine.runs.find(&method(:service_create?))
    mounts = created.each_cons(2).select { |flag, _| flag == "-v" }.map(&:last)

    Then "build is a one-shot run of the linux image; test-server an exec into the server image's persistent container, created with its volume and the checkout mounted — both through the engine, each the command in the checkout, nothing exec'd"
    checkout = Dev::BuildContainer.workspace_path(@root)
    0 * Kernel.exec
    statuses == [0, 0]
    run = @engine.runs.find { |verb, *_rest| verb == "run" }
    run.first(2) == ["run", "--rm"]
    run.last(4) == [linux.ref, "sh", "-c", "./bin/build.sh"]
    run.each_cons(2).include?(["-w", checkout])
    exec = @engine.runs.find { |verb, *_rest| verb == "exec" }
    exec == ["exec", "-w", checkout, Dev::BuildContainer.service_container_name(server.ref, @root), "sh", "-c", "./bin/test-server.sh"]
    created.include?(server.ref)
    mounts.include?("/e:/ue")
    mounts.include?("#{checkout}:#{checkout}")
  end

  test "environment: host runs the command here, whatever the lock pins" do
    Given
    lock(image_pin("snappy-linux"), image_pin("snappy-server"))
    runner = runner(COMMANDS)

    When
    exec!(runner, ["editor"])

    Then "shadowenv exec on this host, no docker"
    1 * Kernel.exec(has_entries("RUBYLIB" => anything), "shadowenv", "exec", "--dir", @root.to_s, "--", "sh", "-c", includes("./bin/editor.sh"))
  end

  test "a container-placed run prints the crossing line once; a host run prints nothing extra" do
    Given
    lock(image_pin("snappy-linux"), image_pin("snappy-server"))
    ui = typed_mock(Dev::Ui)
    runner = runner(COMMANDS, ui:)

    When
    exec!(runner, ["build"])
    exec!(runner, ["editor"])

    Then
    _ * ui.print_header
    _ * Kernel.exec
    1 * ui.print_remote_crossing(destination: "in snappy-linux (container)", workspace: "the checkout, mounted")
    0 * ui.print_remote_crossing(destination: includes("host"), workspace: anything)
  end

  test "dev help shows each project command's environment on this machine; builtins are not annotated" do
    Given "a Mac: neither image is native here"
    lock(image_pin("snappy-linux"), image_pin("snappy-server"))
    out = StringIO.new
    runner = runner(COMMANDS, out:)

    When
    runner.run(["help"])
    lines = out.string.lines.map(&:chomp)

    Then "a trailing column per project command, in a container where the host rule enters one"
    lines.include?("  build        Build the game   snappy-linux (container)")
    lines.include?("  test-server  Test the server  snappy-server (container)")
    lines.include?("  editor       Open the editor  host")
    lines.grep(/^  deps /).first == "  deps …       Manage dependencies"
  end

  test "dev help <cmd> says the environment in a sentence" do
    Given
    lock(image_pin("snappy-linux"), image_pin("snappy-server"))
    out = StringIO.new
    runner = runner(COMMANDS, out:)

    When
    runner.run(["help", "build"])

    Then
    out.string == "Usage: dev build [args...]\n\nBuild the game\nRuns in snappy-linux, in a container on this machine.\n"
  end

  test "a command naming none among several pins fails at load — at dev help, with both names listed" do
    Given
    lock(image_pin("snappy-linux"), image_pin("snappy-server"))
    runner = runner(COMMANDS.merge("lint" => { "run" => "./bin/lint.sh" }))

    When
    runner.run(["help"])

    Then "the refusal names the command, both images, and the key to add"
    0 * Kernel.exec
    exit = raises SystemExit
    exit.status == 1
    @stderr.string.include?("dev: `lint` runs in a container but names no image")
    @stderr.string.include?("snappy-linux, snappy-server")
    @stderr.string.include?("environment: <name>")
  end

  test "a command naming an image the lock does not pin fails at load with the pin list, whatever command is asked for: #{argv.inspect}" do
    Given
    lock(image_pin("snappy-linux"), image_pin("snappy-server"))
    runner = runner(COMMANDS.merge("deploy" => { "run" => "./bin/deploy.sh", "environment" => "snappy-srv" }))

    When
    runner.run(argv)

    Then
    0 * Kernel.exec
    exit = raises SystemExit
    exit.status == 1
    @stderr.string.include?("dev: `deploy` runs in `snappy-srv`, which the lock does not pin")
    @stderr.string.include?("snappy-linux, snappy-server")

    Where
    argv      | _
    ["help"]  | 0
    ["build"] | 0
  end

  test "an image block without platform locks the platform read from the floor, and the lock places every platform's build in it (dev#876)" do
    Given "the image block as cellbound-3d writes it after the retirement, locked through the real DSL materialization over a manifest list"
    config = Dev::Deps.define do
      image "snappy-linux", from: "ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3" do
        apt "winbind"
      end
    end
    lock(image_pin("snappy-linux", config.declarations[0].materialization.merge("platforms" => ["linux/arm64", "linux/amd64"])))
    out = StringIO.new
    runner = runner(
      COMMANDS.slice("editor"),
      out:,
      targets: {
        "snappy" => { "platforms" => ["win64", "linux64"], "environment" => "snappy-linux" },
        "snappy-editor" => { "platforms" => ["linux64", "macos"], "environment" => { "linux64" => "snappy-linux", "macos" => "host" } },
      },
    )

    When
    runner.run(["help", "build"])

    Then "the lock records linux/amd64; both of the client's builds list placed in the image; nothing refused"
    config.deprecations.empty?
    Dev::Deps::LockfileStore.new(dir: @root).read.pins.find { |pin| pin.name == "snappy-linux" }.metadata["platform"] == "linux/amd64"
    out.string.include?("snappy-win64")
    out.string.include?("snappy-linux64")
    out.string.scan("snappy-linux ").size >= 2
    @stderr.string.empty?
  end

  test "platform and target_platforms in the image block are read with a deprecated: line each and reach no lock; the project loads and runs (dev#876)" do
    Given "the image block as cellbound-3d wrote it before the retirement"
    config = Dev::Deps.define do
      image "snappy-linux", from: "ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3" do
        platform "linux/amd64"
        target_platforms :win64, :linux64
      end
    end
    lock(image_pin("snappy-linux", config.declarations[0].materialization))
    runner = runner(
      COMMANDS.slice("editor"),
      targets: { "snappy" => { "platforms" => ["win64", "linux64"], "environment" => "snappy-linux" } },
    )

    When
    exec!(runner, ["editor"])

    Then "one note per line names the drop; the lock carries no target_platforms; the command ran"
    config.deprecations.size == 2
    config.deprecations[0].include?("`platform \"linux/amd64\"` on image \"snappy-linux\" is retired")
    config.deprecations[1].include?("`target_platforms :win64, :linux64` on image \"snappy-linux\" is retired")
    1 * Kernel.exec(anything, "shadowenv", "exec", "--dir", @root.to_s, "--", "sh", "-c", includes("./bin/editor.sh"))
    !Dev::Deps::LockfileStore.new(dir: @root).read.pins.find { |pin| pin.name == "snappy-linux" }.metadata.key?("target_platforms")
    !@stderr.string.include?("does not produce")
    !@stderr.string.include?("the lock does not pin")
  end

  test "a lock another dev locked keeps its remediation reachable: the message once on stderr, help without the column, a project command refused" do
    Given "a pin whose stored digest is not this dev's"
    lock(image_pin("snappy-linux"))
    lockfile = Dev::Deps::LockfileStore.new(dir: @root)
    lockfile.write(Dev::Deps::Lockfile.new(lockfile.read.pins.map { |pin| pin.with(metadata: pin.metadata.merge(Dev::EnvironmentImage::DIGEST_KEY => "f" * 64)) }))
    out = StringIO.new
    runner = runner(COMMANDS, out:)
    runner.run(["help"])

    When "a project command is asked to run"
    runner.run(["build"])

    Then
    0 * Kernel.exec
    exit = raises SystemExit
    exit.status == 1
    @stderr.string.scan("run: dev deps update").size >= 1
    out.string.include?("  build        Build the game\n")
    @stderr.string.include?("`./bin/build.sh` has no environment bound")
  end

  test "runs_on: is refused at load with its one-line replacement (dev#409)" do
    Given
    lock(image_pin("snappy-linux"))
    runner = runner({ "build" => { "run" => "./bin/build.sh", "runs_on" => "snappy-linux" }, "editor" => { "run" => "./bin/editor.sh", "runs_on" => "host" } })

    When
    runner.run(["build"])

    Then
    0 * Kernel.exec
    exit = raises SystemExit
    exit.status == 1
    @stderr.string.include?("`runs_on:` is `environment:`")
    @stderr.string.include?("commands.build.runs_on: \"snappy-linux\" → `environment: snappy-linux`")
    @stderr.string.include?("commands.editor.runs_on: \"host\" → `environment: host`")
  end

  test "whatever the lock pins, container: and every build.container.* key are refused at load with their migration" do
    Given "a lock pinning no image under a dev.yml still on the old shape — the Dockerfile path it was on is gone"
    lock(Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "3.31", hash: "SHA256=0", metadata: {}))
    (@root / "Dockerfile").write("FROM --platform=linux/amd64 ubuntu:24.04\n")
    runner = runner(
      { "build" => { "run" => "./bin/build.sh" }, "editor" => { "run" => "./bin/editor.sh", "container" => false } },
      build: { "container" => { "image" => "snappy-linux", "registry" => "jpduchesne89", "persist" => true,
                                "volumes" => ["/e:/ue"], "resources" => { "cpus" => 8 } } },
    )

    When
    runner.run(["build"])

    Then "one message: each retired key and where it goes"
    0 * Kernel.exec
    exit = raises SystemExit
    exit.status == 1
    @stderr.string.include?("declare an `image` block in dependencies.rb")
    @stderr.string.include?("build.container.image → delete it")
    @stderr.string.include?("build.container.registry → delete it")
    @stderr.string.include?("build.container.persist → `persist true` in the `image` block")
    @stderr.string.include?("build.container.volumes → `volume \"…\"` lines in the `image` block")
    @stderr.string.include?("build.container.resources → `engine:` at the top level of dev.yml")
    @stderr.string.include?("commands.editor.container: false → `environment: host`")
  end

  private

  # The fake engine's answer to each docker call (see setup). A method, not
  # a block: RSpock's source rewrite gives one-parameter blocks a trailing
  # comma, which splats an Array argument.
  def docker_succeeds?(args)
    args.first(2) != ["container", "inspect"]
  end

  # Whether a recorded docker call created a persistent service container.
  def service_create?(args)
    args.first(2) == ["run", "-d"]
  end

  # Run a command to its end and answer its exit status. A container-placed
  # run exits with the container's status; a host run's exec is faked and
  # "returns", which the executor's never-returns contract reports — both
  # expected here, and the host run has no status to answer.
  def exec!(runner, argv)
    runner.run(argv)
    nil
  rescue Dev::Cli::ProjectExecutor::ExecReturnedError
    nil
  rescue SystemExit => e
    e.status
  end

  # A Runner over a dev.yml written into the fixture root, composed for a
  # bare Mac (neither image's platform, no marker: nothing is native here,
  # so both commands reach their container).
  def runner(commands, build: nil, targets: nil, ui: RecordingUi.new, out: StringIO.new)
    yaml = { "name" => "fixture", "commands" => commands }
    yaml["build"] = build if build
    yaml["targets"] = targets if targets
    (@root / "dev.yml").write(YAML.dump(yaml))
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: (@root / "no-marker").to_s))
    Dev::Cli::Runner.new(dev_yaml_path: @root / "dev.yml", ui:, out:, host_rule:, host_os: "darwin",
      hosts_factory: method(:remote_hosts).to_proc)
  end

  # The project's container over the fake engine — a host whose gh holds
  # no login, so the developer's own token never enters an expected argv
  # — and, for the runner transport, a sync step that pushes nothing.
  def remote_hosts(project)
    Dev::Cli::Runner::RemoteHosts.new(
      containers: Dev::ProjectContainer.new(
        ui: RecordingUi.new, project_root: project.root, engine_hint: project.engine, client: Dev::BuildContainer.new(engine: @engine, ui: RecordingUi.new),
        github_token: Dev::ContainerGithubToken.new(source: -> { nil }),
      ),
      sync_for: ->(_root) { ScriptedRemote::CannedSync.new },
    )
  end

  # Lock the pins and return their images.
  def lock(*pins)
    stamped = Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new(pins))
    Dev::Deps::LockfileStore.new(dir: @root).write(stamped)
    Dev::Deps::LockfileStore.new(dir: @root).read.images
      .map { |pin| Dev::EnvironmentImage.from_pin(pin) }
  end

  def image_pin(name, extra = {})
    Dev::Deps::Dependency.new(
      name: name, integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
        "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
      }.merge(extra),
    )
  end
end

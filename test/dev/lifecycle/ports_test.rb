# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/recording_publisher"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::PortsTest < Minitest::Test
  BUILDER = Dev::Lifecycle::BuilderSpec
  PACKAGER = Dev::Lifecycle::PackagerSpec

  test "a build: line becomes a ScriptBuilder at the project root; no build: is the identity builder, the checkout (dev#674)" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    scripted = Dev::Lifecycle::TargetDeclaration.new(name: "cellbound-3d", builder: BUILDER::Script.new(command: "./bin/build"))
    unscripted = Dev::Lifecycle::TargetDeclaration.new(name: "rspock")

    Expect
    ports.builder_for(scripted).is_a?(Dev::Lifecycle::ScriptBuilder)
    ports.builder_for(scripted).command == "./bin/build"
    ports.builder_for(unscripted).is_a?(Dev::Lifecycle::CheckoutBuilder)
    ports.builder_for(unscripted).name == "checkout"
  end

  test "builder: fleet becomes the fleet builder over the pools file the target names (dev#1082)" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    bare = Dev::Lifecycle::TargetDeclaration.new(name: "fleet", builder: BUILDER::Fleet.new)
    placed = Dev::Lifecycle::TargetDeclaration.new(name: "fleet", builder: BUILDER::Fleet.new(pools: Pathname("fleet/pools.yml")))

    Expect
    ports.builder_for(bare).is_a?(Dev::Fleet::Builder)
    ports.builder_for(bare).name == "fleet"
    ports.builder_for(bare).target_options_schema == ["pools"]
    ports.builder_for(placed).is_a?(Dev::Fleet::Builder)
  end

  test "a target's run: line becomes a ScriptLauncher at the project root; a target with none has no launcher to ask for (dev#754)" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    runnable = Dev::Lifecycle::TargetDeclaration.new(name: "snappy-steam", launcher: Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/editor.sh"))
    inert = Dev::Lifecycle::TargetDeclaration.new(name: "rspock")

    When
    ports.launcher_for(inert)

    Then
    error = raises(Dev::Lifecycle::Ports::NoLauncherDeclaredError)
    error.message == "target 'rspock' declares no `run:`; the verb checks TargetDeclaration#runnable? before asking"
    ports.launcher_for(runnable).is_a?(Dev::Lifecycle::ScriptLauncher)
    ports.launcher_for(runnable).command == "./bin/editor.sh"
    ports.launcher_for(runnable).to_s == "./bin/editor.sh"
  end

  test "each packager declaration becomes its port: #{spec}" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    target = Dev::Lifecycle::TargetDeclaration.new(name: "rspock", packager: spec)

    Expect
    ports.packager_for(target).is_a?(port_class)
    ports.packager_for(target).to_s == rendered

    Where
    spec                                                                                                           | port_class                       | rendered
    Dev::Lifecycle::PackagerSpec::Archive.new                                                                      | Dev::Lifecycle::Archive          | "archive"
    Dev::Lifecycle::PackagerSpec::Archive.new(form: Dev::Lifecycle::Archive::Form::Tar.new)                        | Dev::Lifecycle::Archive          | "archive (tar)"
    Dev::Lifecycle::PackagerSpec::Archive.new(vendor: true)                                                        | Dev::Lifecycle::VendoredPackager | "archive, vendored"
    Dev::Lifecycle::PackagerSpec::Archive.new(form: Dev::Lifecycle::Archive::Form::Tar.new, vendor: true)          | Dev::Lifecycle::VendoredPackager | "archive (tar), vendored"
    Dev::Lifecycle::PackagerSpec::Archive.new(files: Dev::Lifecycle::FileSelection.parse(["bin", "lib"]))          | Dev::Lifecycle::Archive          | "archive, files: bin lib"
    Dev::Lifecycle::PackagerSpec::Archive.new(files: Dev::Lifecycle::FileSelection.parse(["exe"]), vendor: true)   | Dev::Lifecycle::VendoredPackager | "archive, files: exe, vendored"
    Dev::Lifecycle::PackagerSpec::AsIs.new                                                                         | Dev::Lifecycle::AsIsPackager     | "as-is"
    Dev::Lifecycle::PackagerSpec::AsIs.new(kind: Dev::Lifecycle::ArtifactKind::Gem)                                | Dev::Lifecycle::AsIsPackager     | "as-is"
    Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock")                                                      | Dev::Lifecycle::RubygemPackager  | "rubygem (rspock)"
    Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "x", root: "gems/x")                                           | Dev::Lifecycle::RubygemPackager  | "rubygem (x at gems/x)"
    Dev::Lifecycle::PackagerSpec::None.new                                                                         | Dev::Lifecycle::NonePackager     | "none"
    Dev::Lifecycle::PackagerSpec::Script.new(command: "./bin/package")                                             | Dev::Lifecycle::ScriptPackager   | "./bin/package"
  end

  test "an archive declaration's files: reaches the Archive port as its selection" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    files = Dev::Lifecycle::FileSelection.parse(["bin", "!bin/scratch"])
    target = Dev::Lifecycle::TargetDeclaration.new(name: "dev-core", packager: PACKAGER::Archive.new(files:))

    Expect
    ports.packager_for(target).files == files
  end

  test "a channel's run: line becomes a ScriptPublisher at the project root" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    channel = Dev::Lifecycle::Channel.new(
      name: "staging",
      accepts: [Dev::Lifecycle::TargetPattern.new(declaration: Dev::Lifecycle::TargetDeclaration.new(name: "rspock"))],
      publisher: Dev::Lifecycle::PublisherSpec::Script.new(command: "./bin/stage"),
    )

    Expect
    ports.publisher_for(channel).is_a?(Dev::Lifecycle::ScriptPublisher)
    ports.publisher_for(channel).command == "./bin/stage"
  end

  test "a channel naming an integration gets the publisher the lock contributed under that name (dev#422)" do
    Given
    steam = RecordingPublisher.new
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"), publishers: { "steam" => steam, "brew" => RecordingPublisher.new })
    channel = Dev::Lifecycle::Channel.new(
      name: "steam",
      accepts: [Dev::Lifecycle::TargetPattern.new(declaration: Dev::Lifecycle::TargetDeclaration.new(name: "rspock"))],
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam"),
    )

    Expect
    ports.publisher_for(channel).equal?(steam)
  end

  test "a channel naming a publisher the lock did not contribute is a wiring error naming what it did" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"), publishers: { "brew" => RecordingPublisher.new })
    channel = Dev::Lifecycle::Channel.new(
      name: "steam",
      accepts: [Dev::Lifecycle::TargetPattern.new(declaration: Dev::Lifecycle::TargetDeclaration.new(name: "rspock"))],
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam"),
    )

    When
    ports.publisher_for(channel)

    Then
    error = raises Dev::Lifecycle::Ports::UnknownPublisherError
    error.message.include?("channel 'steam' names the steam publisher")
    error.message.include?("it contributes: brew")
  end

  test "a lock contributing no publisher at all says so, rather than listing nothing" do
    Given
    ports = Dev::Lifecycle::Ports.new(project_root: Pathname("/project"))
    channel = Dev::Lifecycle::Channel.new(
      name: "steam",
      accepts: [Dev::Lifecycle::TargetPattern.new(declaration: Dev::Lifecycle::TargetDeclaration.new(name: "rspock"))],
      publisher: Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam"),
    )

    When
    ports.publisher_for(channel)

    Then
    error = raises Dev::Lifecycle::Ports::UnknownPublisherError
    error.message.include?("(it contributes: none)")
  end

  test "the script ports run at the project root the Ports were built over, through its shell" do
    Given "a project whose scripts leave a trace, and a target declaring both"
    root = Pathname(Dir.mktmpdir("ports-"))
    project = root / "project"
    project.mkpath
    declaration = Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d",
      builder: BUILDER::Script.new(command: 'echo built > "$DEV_STAGE/built.txt"'),
      launcher: Dev::Lifecycle::LauncherSpec::Script.new(command: 'cat "$DEV_STAGE/built.txt" > ran.txt; echo "$@" >> ran.txt'),
      packager: PACKAGER::Script.new(command: 'cp "$DEV_STAGE/built.txt" "$DEV_ARTIFACT.txt"'),
    )
    ports = Dev::Lifecycle::Ports.new(project_root: project)
    target = T.must(declaration.targets.first)
    stage = root / "stage"

    When
    ports.builder_for(declaration).build(target, stage)
    ports.launcher_for(declaration).launch(target, stage, [])
    packed = ports.packager_for(declaration).package(target, stage, root / "store/cellbound-3d")

    Then
    (project / "ran.txt").read == "built\n\n"
    packed.archive == root / "store/cellbound-3d.txt"
    packed.archive.read == "built\n"

    Cleanup
    FileUtils.rm_rf(root)
  end
end

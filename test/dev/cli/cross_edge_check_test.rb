# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/deps/dependency"
require "dev/environment_image"
require "dev/lifecycle"
require "dev/cli/cross_edge_check"
require "dev/cli/placement"
require "dev/cli/target_placement"

transform!(RSpock::AST::Transformation)
class Dev::Cli::CrossEdgeCheckTest < Minitest::Test
  CHECK = Dev::Cli::CrossEdgeCheck
  DECLARATION = Dev::Lifecycle::TargetDeclaration
  EDGES = Dev::Lifecycle::TargetEdges
  PLATFORM = Dev::Lifecycle::Platform
  BUILDER = Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
  RUN = Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/test.sh")
  NONE = Dev::Lifecycle::PackagerSpec::None.new
  HOST = Dev::Cli::Placement::Host.new

  test "a cross edge whose dependency's platform the consumer's image executes passes: the win64 build runs the linux64 pak tool in the Linux image (dev#878)" do
    Given "the plan's shape: pak-tool linux64, app over win64 and linux64, both in the Linux image"
    pak_tool = DECLARATION.new(name: "pak-tool", platforms: [PLATFORM::Linux64], builder: BUILDER)
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64, PLATFORM::Linux64], builder: BUILDER, depends_on: ["pak-tool-linux64"])
    declarations = [pak_tool, app]
    placements = {
      "pak-tool" => placement(pak_tool, { PLATFORM::Linux64 => linux_image }),
      "app" => placement(app, { PLATFORM::Win64 => linux_image, PLATFORM::Linux64 => linux_image }),
    }

    When
    check(declarations, placements).assert_executable!

    Then "nothing refused"
    true
  end

  test "a cross edge whose dependency the consumer's image cannot run is refused at load, naming both targets and the environment" do
    Given "the win64 app, in the Linux image, on a macos-only tool"
    tool = DECLARATION.new(name: "mac-tool", platforms: [PLATFORM::Macos], builder: BUILDER)
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64], builder: BUILDER, depends_on: ["mac-tool-macos"])
    declarations = [tool, app]
    placements = { "mac-tool" => placement(tool, { PLATFORM::Macos => HOST }), "app" => placement(app, { PLATFORM::Win64 => linux_image }) }

    When
    check(declarations, placements).assert_executable!

    Then
    error = raises(CHECK::InexecutableDependencyError)
    error.message.include?("`app-win64` depends on `mac-tool-macos` across platforms")
    error.message.include?("app-linux, where `app-win64` builds, does not execute macos")
    error.message.include?("a cross edge is a build-host tool the build runs")
  end

  test "a host-placed build runs only its own platform's tools, whatever machine loads the dev.yml: a cross edge from it is refused on #{host}" do
    Given "the win64 app on the host, on the linux64 pak tool"
    pak_tool = DECLARATION.new(name: "pak-tool", platforms: [PLATFORM::Linux64], builder: BUILDER)
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64], builder: BUILDER, depends_on: ["pak-tool-linux64"])
    declarations = [pak_tool, app]
    placements = {
      "pak-tool" => placement(pak_tool, { PLATFORM::Linux64 => linux_image }, host:),
      "app" => placement(app, { PLATFORM::Win64 => HOST }, host:),
    }

    When
    check(declarations, placements).assert_executable!

    Then
    error = raises(CHECK::InexecutableDependencyError)
    error.message.include?("`app-win64` depends on `pak-tool-linux64` across platforms")
    error.message.include?("the win64 host, where `app-win64` builds, does not execute linux64")

    Where
    host
    PLATFORM::Win64
    PLATFORM::Linux64
  end

  test "a same-platform edge, and an edge from or to a platform-less target, is no cross edge: nothing is asked of the environment" do
    Given "a Mac-only check on the host building on the linux64 editor, a lib without platforms, and the editor building on the lib"
    lib = DECLARATION.new(name: "lib", builder: BUILDER)
    editor = DECLARATION.new(name: "editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos], builder: BUILDER, depends_on: ["lib"])
    editor_check = DECLARATION.new(name: "editor-check", depends_on: ["editor-linux64", "lib"], launcher: RUN, packager: NONE)
    declarations = [lib, editor, editor_check]
    placements = {
      "lib" => placement(lib, { nil => HOST }),
      "editor" => placement(editor, { PLATFORM::Linux64 => linux_image, PLATFORM::Macos => HOST }),
      "editor-check" => placement(editor_check, { nil => HOST }),
    }

    When
    check(declarations, placements).assert_executable!

    Then "nothing refused"
    true
  end

  test "edges declared per platform are checked per block: the block whose dependency the environment cannot run is the one refused" do
    Given "tests whose linux64 block runs the linux64 tool in the Linux image, and whose macos block runs it on the Mac host"
    tool = DECLARATION.new(name: "tool", platforms: [PLATFORM::Linux64], builder: BUILDER)
    tests = DECLARATION.new(
      name: "tests",
      launcher: RUN,
      packager: NONE,
      platforms: { PLATFORM::Linux64 => EDGES.new(depends_on: ["tool"]), PLATFORM::Macos => EDGES.new(depends_on: ["tool-linux64"]) },
    )
    declarations = [tool, tests]
    placements = {
      "tool" => placement(tool, { PLATFORM::Linux64 => linux_image }),
      "tests" => placement(tests, { PLATFORM::Linux64 => linux_image, PLATFORM::Macos => HOST }),
    }

    When
    check(declarations, placements).assert_executable!

    Then
    error = raises(CHECK::InexecutableDependencyError)
    error.message.include?("`tests-macos` depends on `tool-linux64` across platforms, and the macos host")
  end

  private

  def check(declarations, placements)
    closure = Dev::Lifecycle::Closure.new(declarations:, lock_groups: { project: [], build: [] }, kinds: Dev::Deps::Registry.kinds)
    CHECK.new(closure:, placements:)
  end

  def placement(declaration, placements, host: PLATFORM::Linux64)
    Dev::Cli::TargetPlacement.new(declaration:, placements:, host_platform: host)
  end

  def linux_image
    Dev::Cli::Placement::Image.new(image: Dev::EnvironmentImage.from_pin(linux_image_pin))
  end

  def linux_image_pin
    Dev::Deps::Dependency.new(
      name: "app-linux", integration: :image, group: :project, version: "1", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
        "registry" => "ghcr.io/d3mlabs", "apt" => [],
      },
    )
  end
end

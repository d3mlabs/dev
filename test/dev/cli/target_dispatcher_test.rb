# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/target_dispatcher"
require "dev/ui"
require "dev/deps/dependency"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/enrolled_runner_lookup"
require "dev/environment_image"
require "dev/host_environment"
require "dev/cli/host_rule"
require "dev/lifecycle"
require "dev/cli/placement"
require "dev/project_container"
require "dev/cli/remote_dispatches"
require "dev/settings"
require "dev/cli/target_placement"
require "fileutils"
require "pathname"
require "stringio"
require "support/fake_gh"
require "support/lifecycle_fixtures"
require "tmpdir"

# The verbs' shared placement step against a real host marker in a temp
# dir, as DispatchResolverTest drives the resolver.
transform!(RSpock::AST::Transformation)
class Dev::Cli::TargetDispatcherTest < Minitest::Test
  include LifecycleFixtures
  include SorbetHelper

  # The repo has no enrolled runner online.
  class NoneEnrolled < Dev::EnrolledRunnerLookup
    def available
      nil
    end
  end

  def setup
    @dir = Pathname(Dir.mktmpdir("build-dispatcher"))
    @marker = (@dir / "environment").to_s
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  def image
    Dev::EnvironmentImage.from_pin(
      Dev::Deps::Dependency.new(
        name: "cellbound-3d-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
        metadata: {
          "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
          "registry" => "ghcr.io/d3mlabs", "apt" => [], "target_platforms" => ["win64", "linux64"],
        },
      ),
    )
  end

  # The client in the image, the gem on the host; the machine is a Mac.
  def placements(host_platform: PLATFORM::Macos)
    {
      "cellbound-3d" => Dev::Cli::TargetPlacement.new(
        declaration: client_declaration,
        placements: { PLATFORM::Win64 => Dev::Cli::Placement::Image.new(image: image), PLATFORM::Linux64 => Dev::Cli::Placement::Host.new },
        host_platform: host_platform,
      ),
      "rspock" => Dev::Cli::TargetPlacement.new(declaration: gem_declaration, placements: { nil => Dev::Cli::Placement::Host.new }, host_platform: host_platform),
    }
  end

  def dispatcher(placements: self.placements)
    host_rule = Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: @marker), inside_container: false)
    remotes = Dev::Cli::RemoteDispatches.new(
      root: @dir, ui: typed_mock(Dev::Ui), out: StringIO.new, runs: Dev::Lifecycle::WorkflowRuns.new(gh: FakeGh.new(root: @dir)),
      containers: Dev::ProjectContainer.new(ui: RecordingUi.new, project_root: @dir),
    )
    settings = Dev::Settings.new(config_path: (@dir / "config.yml").to_s, system_config_path: (@dir / "none.yml").to_s)
    resolver = Dev::Cli::DispatchResolver.new(host_rule: host_rule, remotes: remotes, enrolled: NoneEnrolled.new, settings: settings)
    Dev::Cli::TargetDispatcher.new(placements: placements, resolver: resolver)
  end

  test "placement_for and buildable_here? read the bound target placement" do
    Expect
    dispatcher.bound?(target("rspock"))
    !dispatcher(placements: {}).bound?(target("rspock"))
    dispatcher.placement_for(target("cellbound-3d-win64-dev")) == Dev::Cli::Placement::Image.new(image: image)
    dispatcher.placement_for(target("rspock")) == Dev::Cli::Placement::Host.new
    dispatcher.buildable_here?(target("rspock"))
    !dispatcher.buildable_here?(target("cellbound-3d-linux64-dev"))
    dispatcher(placements: placements(host_platform: PLATFORM::Linux64)).buildable_here?(target("cellbound-3d-linux64-dev"))
  end

  test "executes? reads the bound target placement: the Linux image runs no win64 binary, the host runs its own platform's (dev#754)" do
    Expect
    dispatcher.executes?(target("rspock"))
    !dispatcher.executes?(target("cellbound-3d-win64-dev"))
    !dispatcher.executes?(target("cellbound-3d-linux64-dev"))
    dispatcher(placements: placements(host_platform: PLATFORM::Linux64)).executes?(target("cellbound-3d-linux64-dev"))
  end

  test "a host build this machine produces dispatches native" do
    Expect
    dispatcher.dispatch_for(target("rspock")) == Dev::Cli::Dispatch::Native.new
  end

  test "an image build is native on a host provisioned from the image" do
    Given
    File.write(@marker, image.marker)

    Expect
    dispatcher.dispatch_for(target("cellbound-3d-win64-dev")) == Dev::Cli::Dispatch::Native.new
  end

  test "an image build on a bare host with no runner to go to goes to the project's container of the image" do
    When
    dispatch = dispatcher.dispatch_for(target("cellbound-3d-win64-dev"))

    Then
    dispatch.is_a?(Dev::Cli::Dispatch::Remote)
    dispatch.transport.is_a?(Dev::Cli::Transport::LocalContainer)
  end

  test "`--container` sends an image build the host could do natively to the container, no questions asked" do
    Given "a host provisioned from the image"
    File.write(@marker, image.marker)

    When
    dispatch = dispatcher.dispatch_for(target("cellbound-3d-win64-dev"), container: true)

    Then
    dispatch.is_a?(Dev::Cli::Dispatch::Remote)
    dispatch.transport.is_a?(Dev::Cli::Transport::LocalContainer)
  end

  test "`--container` for a host build this machine cannot do is refused for the lack of an image, not the platform" do
    When
    dispatcher.dispatch_for(target("cellbound-3d-linux64-dev"), container: true)

    Then
    raises Dev::Cli::DispatchResolver::NoContainerForHostError
  end

  test "a host build of a platform this machine is not is refused before any dispatch" do
    When
    dispatcher.dispatch_for(target("cellbound-3d-linux64-dev"))

    Then
    error = raises(Dev::Cli::TargetPlacement::HostDoesNotProduceError)
    error.message.include?("`cellbound-3d-linux64-dev` builds on the host, and this host is macos")
  end

  test "`--runner` sends #{what} to the label without asking whether this machine could produce it: the runner does" do
    When
    dispatch = dispatcher.dispatch_for(target(name), runner: "linux-pool")

    Then
    dispatch.is_a?(Dev::Cli::Dispatch::Remote)
    dispatch.transport.runner == "linux-pool"

    Where
    what                                  | name
    "an image build on a bare host"       | "cellbound-3d-win64-dev"
    "a host build this machine cannot do" | "cellbound-3d-linux64-dev"
    "a host build this machine can do"    | "rspock"
  end

  test "a target with no placement bound (the lock was unreadable at load) refuses with the re-lock" do
    When
    dispatcher(placements: {}).dispatch_for(target("rspock"))

    Then
    error = raises(Dev::Cli::TargetDispatcher::UnboundTargetError)
    error.message == "`rspock` has no environment bound: the lock could not place it at load — re-lock it (dev deps update) and retry"
  end
end

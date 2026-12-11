# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/builtins/container_up_command"
require "dev/cli/builtins/container_down_command"
require "dev/cli/builtins/container_exec_command"
require "dev/cli/builtins/container_reset_command"
require "dev/cli/builtins/container_status_command"
require "dev/container_dev_provisioner"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile_store"
require "dev/deps/selection"
require "dev/environment_image"
require "dev/host_environment"
require "dev/cli/host_rule"
require "dev/container_user_aligner"
require "dev/engine_provisioner"
require "support/fake_container_engine"
require "support/fake_registry_login"
require "dev/lifecycle/workspace"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::ContainerCommandsTest < Minitest::Test
  include SorbetHelper

  ROOT = Pathname.new("/tmp/container-commands-test")
  TAG = "ghcr.io/d3mlabs/myapp-linux:deadbeef"
  CURRENT = "dev-myapp-linux-abc-deadbeef"

  # Lock shapes for the exec refusals: which images persist a container.
  NONE_PERSISTED = { "myapp-linux" => {} }.freeze
  ONE_PERSISTED = { "snappy-linux" => { "persist" => true }, "snappy-server" => {} }.freeze
  BOTH_PERSISTED = { "snappy-linux" => { "persist" => true }, "snappy-server" => { "persist" => true } }.freeze

  def setup
    @roots = []
  end

  def teardown
    @roots.each { |root| FileUtils.rm_rf(root) }
    super
  end

  # --- traits -----------------------------------------------------------------

  test "#{klass} is a visible Environment verb; #{klass} is staleness-exempt: #{exempt}" do
    Given "the builtin over a stand-in client"
    command = klass.new(container_client: client, out: StringIO.new, ui: RecordingUi.new)

    Expect "the declarative traits"
    command.category == Dev::Cli::Command::Category::Environment
    command.hidden? == false
    command.staleness_exempt? == exempt
    command.stamps? == false

    Where
    klass                                      | exempt
    Dev::Cli::Builtins::ContainerUpCommand     | true
    Dev::Cli::Builtins::ContainerDownCommand   | true
    Dev::Cli::Builtins::ContainerResetCommand  | true
    Dev::Cli::Builtins::ContainerStatusCommand | true
    Dev::Cli::Builtins::ContainerExecCommand   | true
  end

  test "#{klass} is the #{port} port dev up / dev down compose; its CLI verb is the adapter over it" do
    Given "the builtin"
    command = klass.new(container_client: client, out: StringIO.new, ui: RecordingUi.new)
    context = pinned_project(persist: true)

    When "invoked as a CLI verb"
    command.call(args: no_args, context: context)

    Then "it is the port, and the verb delegated to its one port message with the project alone"
    command.is_a?(port)
    ups * command.up(project: context.project, selection: Dev::Deps::Selection::ALL)
    downs * command.down(project: context.project)

    Where
    klass                                    | port                            | ups | downs
    Dev::Cli::Builtins::ContainerUpCommand   | Dev::Cli::Builtins::ServiceUp   | 1   | 0
    Dev::Cli::Builtins::ContainerDownCommand | Dev::Cli::Builtins::ServiceDown | 0   | 1
  end

  # --- up ---------------------------------------------------------------------

  test "container up brings the engine up from the hint, resolves the image, and starts the service when persisted" do
    Given "a persisted pin with a volume and an engine hint, with every boundary stubbed"
    engine = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24)
    context = pinned_project(persist: true, volumes: ["~/.dev/engines/ue:/ue"], engine: engine)
    root = context.project!.root
    order = sequence("engine, image, service")
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    # call order: the engine is up before the image is resolved and the service started, and the container's user owns the data root before its dev and deps write it
    provisioner.expects(:provision!).with(resources: engine).once.in_sequence(order)
    client.expects(:ensure_environment_image!)
      .with { |image, publish:| image.name == "myapp-linux" && !publish }
      .once.in_sequence(order).returns(TAG)
    client.expects(:ensure_service!).with(TAG, project_root: root, volumes: ["~/.dev/engines/ue:/ue"])
      .once.in_sequence(order).returns(CURRENT)
    user_aligner.expects(:align!).with(CURRENT).once.in_sequence(order).returns(:aligned)
    dev_provisioner.expects(:provision!).with(CURRENT).once.in_sequence(order).returns(:installed)
    deps_installer.expects(:install!).with(CURRENT, image: named("myapp-linux"), workspace: canned_workspace, selection: Dev::Deps::Selection::ALL).once.in_sequence(order)
    out = StringIO.new

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: out,
    ).call(args: no_args, context: context)

    Then "every step is reported: the container's dev, then the deps it installs — an already-aligned user says nothing"
    _ * dev_provisioner.host_version >> "0.2.98"
    out.string == "dev: image ready: #{TAG}\n" \
      "dev: build container up: #{CURRENT}\n" \
      "dev: container dev installed at 0.2.98\n" \
      "dev: container deps installed\n"
  end

  test "up for a selection that leaves the image's group out touches nothing and says the container stays down" do
    Given "a persisted pin in the root group (project) and an up asked for everything but project"
    context = pinned_project(persist: true)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    out = StringIO.new

    When "bringing the service up for --except project"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, deps_installer: deps_installer, out: out,
    ).up(project: context.project!, selection: Dev::Deps::Selection.new(except: [:project]))

    Then "no engine, no image, no install — one line naming the image and the ask"
    0 * provisioner.provision!
    0 * deps_installer.install!
    client.engine.runs.empty?
    out.string == "dev: myapp-linux left down — outside this up's selection (--except project)\n"
  end

  test "up for a selection that keeps the image installs that same selection inside" do
    Given "a persisted pin and an up narrowed to the group it is in, by integration"
    context = pinned_project(persist: true)
    root = context.project!.root
    selection = Dev::Deps::Selection.new(groups: [:project], integration_types: [:image, :brew])
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    provisioner.expects(:provision!).with(resources: nil).once
    client.expects(:ensure_environment_image!).once.returns(TAG)
    client.expects(:ensure_service!).with(TAG, project_root: root, volumes: []).once.returns(CURRENT)
    user_aligner.expects(:align!).with(CURRENT).once.returns(:aligned)
    dev_provisioner.expects(:provision!).with(CURRENT).once.returns(:current)
    deps_installer.expects(:install!).with(CURRENT, image: named("myapp-linux"), workspace: canned_workspace, selection: selection).once

    When "bringing the service up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: StringIO.new,
    ).up(project: context.project!, selection: selection)

    Then "the container's install was asked for exactly what the host was"
    _ * dev_provisioner.host_version >> "0.2.98"
  end

  test "container up sizes the engine from the hint, then resolves the pin through ensure_environment_image!" do
    Given "a checkout whose lock pins its image"
    root = project_root_pinning("linux/amd64")
    engine = Dev::EngineResources::Hint.new(cpus: 8)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    out = StringIO.new

    When "bringing the container up on a host that is not the environment"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: out, host_rule: rule,
    ).call(args: no_args, context: project(root: root, engine: engine))

    Then
    1 * provisioner.provision!(resources: engine)
    1 * client.ensure_environment_image!(named("myapp-linux"), publish: false) >> "ghcr.io/d3mlabs/myapp-linux:deadbeef"
    out.string == "dev: image ready: ghcr.io/d3mlabs/myapp-linux:deadbeef\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  # The engine-floor gate is the provisioner's on this path (dev#400): the
  # image step over the client's engine reads nothing, so `dev up` reads
  # `docker info` once — inside `provision!`, after sizing.
  test "container up measures the engine in the provisioner alone: the image step never reads docker info" do
    Given "a checkout whose lock pins its image, a floor, and a client whose engine would answer docker info"
    root = project_root_pinning("linux/amd64")
    engine = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 16)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client_engine = FakeContainerEngine.new(kind: :docker, capture_result: "12 #{24 * 1_073_741_824}")
    client = Dev::BuildContainer.new(ui: RecordingUi.new, engine: client_engine, registry_login: FakeRegistryLogin.new)

    When "bringing the container up on a host that is not the environment"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: StringIO.new, host_rule: rule,
    ).call(args: no_args, context: project(root: root, engine: engine))

    Then "the image was inspected (and found), and the client's engine was never asked its size"
    1 * provisioner.provision!(resources: engine)
    client_engine.runs.map(&:first) == ["image"]
    client_engine.captures.empty?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "container up over two images: the engine sized once, each image resolved, a service only for the persisted one, in its shape" do
    Given "a lock pinning a persisted image with volumes and run_env, and a plain one"
    root = project_root_pinning("linux/amd64", images: {
      "snappy-linux" => { "persist" => true, "volumes" => ["/e:/ue"], "run_env" => { "WWISE_TOKEN" => "wwise/token" } },
      "snappy-server" => {},
    })
    engine = Dev::EngineResources::Hint.new(cpus: 8)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: out, host_rule: rule,
    ).call(args: no_args, context: project(root: root, engine: engine))

    Then "the engine once; one service — the persisted image's; the plain one stops at its image; the report reads image by image"
    1 * provisioner.provision!(resources: engine)
    1 * client.ensure_environment_image!(named("snappy-linux"), publish: anything) >> "ghcr.io/d3mlabs/snappy-linux:aaaa"
    1 * client.ensure_service!("ghcr.io/d3mlabs/snappy-linux:aaaa", project_root: root, volumes: ["/e:/ue"]) >> "dev-snappy-linux-ws-aaaa"
    1 * deps_installer.install!("dev-snappy-linux-ws-aaaa", image: named("snappy-linux"), workspace: canned_workspace, selection: Dev::Deps::Selection::ALL)
    1 * client.ensure_environment_image!(named("snappy-server"), publish: anything) >> "ghcr.io/d3mlabs/snappy-server:bbbb"
    _ * user_aligner.align! >> :aligned
    _ * dev_provisioner.host_version >> "0.5.0"
    _ * dev_provisioner.provision! >> :current
    out.string == "dev: image ready: ghcr.io/d3mlabs/snappy-linux:aaaa\n" \
      "dev: build container up: dev-snappy-linux-ws-aaaa\n" \
      "dev: container dev current at 0.5.0\n" \
      "dev: container deps installed\n" \
      "dev: image ready: ghcr.io/d3mlabs/snappy-server:bbbb\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the host rule is asked per image: a host provisioned from one image skips that one and brings the other up" do
    Given "two linux/amd64 images, on a host whose marker is one of them"
    root = project_root_pinning("linux/amd64", images: { "snappy-linux" => {}, "snappy-server" => {} })
    server = pinned(root).find { |image| image.name == "snappy-server" }
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: out,
      host_rule: rule(marker: marker_for(root, server)),
    ).call(args: no_args, context: project(root: root))

    Then "the linux image is brought up though the host is its platform too; the server image is the host's own"
    1 * provisioner.provision!
    1 * client.ensure_environment_image!(named("snappy-linux"), publish: anything) >> "ref-linux"
    out.string == "dev: image ready: ref-linux\n" \
      "dev: this host was provisioned from snappy-server@#{server.short_digest} — snappy-server's commands run here, no container\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a host provisioned from an older recipe of the image has drifted: brought up like any other host, and told both digests" do
    Given "the marker names the image under another digest"
    root = project_root_pinning("linux/amd64", images: { "snappy-linux" => {} })
    current = pinned(root).first
    older = Dev::EnvironmentImage.new(
      name: current.name, from: current.from, from_digest: current.from_digest, platform: current.platform,
      apt: ["libnss3"], registry: current.registry,
    )
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: out,
      host_rule: rule(marker: marker_for(root, older)),
    ).call(args: no_args, context: project(root: root))

    Then
    1 * provisioner.provision!
    1 * client.ensure_environment_image! >> "ref-linux"
    out.string == "dev: this host was provisioned from snappy-linux@#{older.short_digest} but the lock's snappy-linux is " \
      "snappy-linux@#{current.short_digest} — its commands run inside until this host is re-imaged\n" \
      "dev: image ready: ref-linux\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "container up reports a user alignment that did something: #{result}" do
    Given "a persisted pin whose container's user could not write the data root"
    context = pinned_project(persist: true)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    out = StringIO.new

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: out,
    ).call(args: no_args, context: context)

    Then "the alignment is reported before the container's dev"
    _ * provisioner.provision!
    _ * client.ensure_environment_image! >> TAG
    _ * client.ensure_service! >> CURRENT
    _ * user_aligner.align! >> result
    _ * dev_provisioner.host_version >> "0.2.98"
    _ * dev_provisioner.provision! >> :current
    _ * deps_installer.install!
    out.string.include?("dev: build container up: #{CURRENT}\n#{line}\ndev: container dev current at 0.2.98\n")

    Where
    result          | line
    :realigned      | "dev: container user took the ids its data root calls for"
    :adopted        | "dev: container user took over the root-owned data root"
    :prefix_adopted | "dev: container user took over its Linuxbrew prefix volume"
  end

  test "container up installs deps over the checkout as the container's transport delivers it — mounted, at its own path — the image riding along for its run_env" do
    Given "a persisted pin"
    context = pinned_project(persist: true, run_env: { "WWISE_TOKEN" => "wwise/token" })
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: StringIO.new,
    ).call(args: no_args, context: context)

    Then "the mounted checkout is the workspace the install is handed with the image"
    _ * provisioner.provision!
    _ * client.ensure_environment_image! >> TAG
    _ * client.ensure_service! >> CURRENT
    _ * user_aligner.align! >> :aligned
    _ * dev_provisioner.host_version >> "0.2.98"
    _ * dev_provisioner.provision! >> :current
    1 * deps_installer.install!(CURRENT, image: named("myapp-linux"), workspace: Dev::Lifecycle::Workspace::Mounted.new(context.project!.root), selection: Dev::Deps::Selection::ALL)
  end

  # --- cold_up ----------------------------------------------------------------

  test "cold_up resolves the image, then provisions dev and installs deps in a one-shot container — never the persistent one" do
    Given "a persisted pin whose boundaries record what they see"
    context = pinned_project(persist: true, volumes: ["~/.dev/engines/ue:/ue"])
    root = context.project!.root
    order = sequence("engine, image, one-shot: dev then deps")
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    # call order: the engine is up before the image is resolved and the one-shot container created, and the container's user owns the data root before its dev and deps write it
    provisioner.expects(:provision!).with(resources: nil).once.in_sequence(order)
    client.expects(:ensure_environment_image!).once.in_sequence(order).returns(TAG)
    client.expects(:with_one_shot_container).with(TAG, project_root: root, volumes: ["~/.dev/engines/ue:/ue"])
      .once.in_sequence(order).yields("dev-myapp-cold-1234")
    user_aligner.expects(:align!).with("dev-myapp-cold-1234").once.in_sequence(order).returns(:aligned)
    dev_provisioner.expects(:provision!).with("dev-myapp-cold-1234").once.in_sequence(order).returns(:installed)
    deps_installer.expects(:install!).with("dev-myapp-cold-1234", image: named("myapp-linux"), workspace: canned_workspace, selection: Dev::Deps::Selection::ALL).once.in_sequence(order)
    out = StringIO.new

    When "cold-upping"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: out,
    ).cold_up(project: context.project!, selection: Dev::Deps::Selection::ALL)

    Then "the steps are reported against the one-shot container"
    0 * client.ensure_service!
    _ * dev_provisioner.host_version >> "0.2.98"
    out.string == "dev: image ready: #{TAG}\n" \
      "dev: cold container up: dev-myapp-cold-1234\n" \
      "dev: container dev installed at 0.2.98\n" \
      "dev: container deps installed\n"
  end

  test "cold_up runs the one-shot install for a non-persisted project too: the topology is the same" do
    Given "a non-persisted pin, the client over a recording engine on a Linux host (a Mac's data root is a second volume)"
    context = pinned_project(persist: false)
    provisioner = typed_mock(Dev::EngineProvisioner)
    engine = FakeContainerEngine.new
    client = Dev::BuildContainer.new(ui: RecordingUi.new, engine: engine, host_os: "linux")
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)

    When "cold-upping"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: StringIO.new,
    ).cold_up(project: context.project!, selection: Dev::Deps::Selection::ALL)

    Then "a one-shot container of the image was created and removed on the engine, and the install ran inside it"
    _ * provisioner.provision!
    _ * client.ensure_environment_image! >> TAG
    _ * user_aligner.align! >> :aligned
    _ * dev_provisioner.host_version >> "0.2.98"
    _ * dev_provisioner.provision! >> :installed
    1 * deps_installer.install!(regexp_matches(/-cold-\h{8}\z/), image: named("myapp-linux"), workspace: canned_workspace, selection: Dev::Deps::Selection::ALL)
    engine.runs.map(&:first) == ["volume", "run", "rm"]
    engine.runs.fetch(1).include?(TAG)
  end

  test "container up reports the container's dev as current when the provisioner found nothing to do" do
    Given "a persisted pin whose container already carries the host's dev"
    context = pinned_project(persist: true)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    user_aligner = typed_mock(Dev::ContainerUserAligner)
    dev_provisioner = typed_mock(Dev::ContainerDevProvisioner)
    deps_installer = typed_mock(Dev::ContainerDepsInstaller)
    out = StringIO.new

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, user_aligner: user_aligner,
      dev_provisioner: dev_provisioner, deps_installer: deps_installer, out: out,
    ).call(args: no_args, context: context)

    Then
    _ * provisioner.provision!
    _ * client.ensure_environment_image! >> TAG
    _ * client.ensure_service! >> CURRENT
    _ * user_aligner.align! >> :aligned
    _ * dev_provisioner.host_version >> "0.2.98"
    _ * dev_provisioner.provision! >> :current
    _ * deps_installer.install!
    out.string.include?("dev: container dev current at 0.2.98\n")
  end

  test "container up on a non-persisted project stops at the image" do
    Given "a pin without persist"
    context = pinned_project(persist: false)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    out = StringIO.new

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: out)
      .call(args: no_args, context: context)

    Then
    _ * provisioner.provision!
    _ * client.ensure_environment_image! >> TAG
    0 * client.ensure_service!
    out.string == "dev: image ready: #{TAG}\n"
  end

  test "container up publishes to the registry only when DEV_PUBLISH_IMAGE=1" do
    Given "the env flag #{flag.inspect}"
    context = pinned_project(persist: false)
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    old = ENV.fetch("DEV_PUBLISH_IMAGE", nil)
    flag.nil? ? ENV.delete("DEV_PUBLISH_IMAGE") : ENV["DEV_PUBLISH_IMAGE"] = flag

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: StringIO.new)
      .call(args: no_args, context: context)

    Then
    _ * provisioner.provision!
    1 * client.ensure_environment_image!(anything, publish: publish) >> TAG

    Cleanup
    old.nil? ? ENV.delete("DEV_PUBLISH_IMAGE") : ENV["DEV_PUBLISH_IMAGE"] = old

    Where
    flag  | publish
    nil   | false
    "0"   | false
    "1"   | true
  end

  test "on a host provisioned from the image, DEV_PUBLISH_IMAGE=1 still publishes the image — and still starts no container" do
    Given "the publisher designation, on a host whose marker is the lock's image"
    context = pinned_project(persist: true)
    root = context.project!.root
    image = pinned(root).first
    provisioner = typed_mock(Dev::EngineProvisioner)
    client = client()
    out = StringIO.new
    old = ENV.fetch("DEV_PUBLISH_IMAGE", nil)
    ENV["DEV_PUBLISH_IMAGE"] = "1"

    When "bringing the container up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: provisioner, out: out, host_rule: rule(marker: marker_for(root, image)),
    ).call(args: no_args, context: context)

    Then "the image is resolved for the registry's sake, then the rule applies"
    1 * provisioner.provision!(resources: nil)
    1 * client.ensure_environment_image!(named("myapp-linux"), publish: true) >> TAG
    0 * client.ensure_service!
    out.string == "dev: image ready: #{TAG}\n" \
      "dev: this host was provisioned from myapp-linux@#{image.short_digest} — myapp-linux's commands run here, no container\n"

    Cleanup
    old.nil? ? ENV.delete("DEV_PUBLISH_IMAGE") : ENV["DEV_PUBLISH_IMAGE"] = old
  end

  test "cold_up on a host provisioned from the image proves nothing a container could: it says so and stops" do
    Given "a host whose marker is the lock's image"
    context = pinned_project(persist: true)
    root = context.project!.root
    image = pinned(root).first
    client = client()
    out = StringIO.new

    When "running the cold bring-up"
    Dev::Cli::Builtins::ContainerUpCommand.new(
      ui: RecordingUi.new, container_client: client, engine_provisioner: typed_mock(Dev::EngineProvisioner), out: out,
      host_rule: rule(marker: marker_for(root, image)),
    ).cold_up(project: context.project!, selection: Dev::Deps::Selection::ALL)

    Then
    0 * client.ensure_environment_image!
    0 * client.with_one_shot_container
    out.string == "dev: this host was provisioned from myapp-linux@#{image.short_digest} — myapp-linux's commands run here, no container\n"
  end

  # --- down / reset -----------------------------------------------------------

  test "container down stops this checkout's running containers and names them: #{description}" do
    Given "a client whose stop_service! reports #{stopped.inspect}"
    client = client()
    out = StringIO.new

    When "bringing the container down"
    Dev::Cli::Builtins::ContainerDownCommand.new(ui: RecordingUi.new, container_client: client, out: out)
      .call(args: no_args, context: project)

    Then
    1 * client.stop_service!(ROOT) >> stopped
    out.string == expected

    Where
    description       | stopped                   | expected
    "nothing running" | []                        | "dev: no build container running.\n"
    "one stopped"     | ["dev-myapp-abc-content"] | "dev: stopped dev-myapp-abc-content — incremental state kept, dev container up restarts it warm.\n"
    "two stopped"     | ["dev-a", "dev-b"]        | "dev: stopped dev-a, dev-b — incremental state kept, dev container up restarts it warm.\n"
  end

  test "container reset removes this checkout's containers and names them: #{description}" do
    Given "a client whose reset_service! reports #{removed.inspect}"
    client = client()
    out = StringIO.new

    When "resetting"
    Dev::Cli::Builtins::ContainerResetCommand.new(ui: RecordingUi.new, container_client: client, out: out)
      .call(args: no_args, context: project)

    Then
    1 * client.reset_service!(ROOT) >> removed
    out.string == expected

    Where
    description | removed                   | expected
    "none"      | []                        | "dev: no build container to remove.\n"
    "one"       | ["dev-myapp-abc-content"] | "dev: removed dev-myapp-abc-content.\n"
    "two"       | ["dev-a", "dev-b"]        | "dev: removed dev-a, dev-b.\n"
  end

  # --- status -----------------------------------------------------------------

  test "container status on a pinned image probes the registry inside its login and says what the image is: floor by digest, platform" do
    Given
    root = project_root_pinning("linux/arm64")
    image = Dev::EnvironmentImage.from_pin(Dev::Deps::LockfileStore.new(dir: root).read.pins.first)
    client = client()
    status = Dev::BuildContainer::ServiceStatus.new(
      image_tag: image.ref, local_image: true, in_registry: true, current_container_name: CURRENT, containers: [],
    )
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerStatusCommand.new(ui: RecordingUi.new, container_client: client, out: out)
      .call(args: no_args, context: project(root: root))

    Then
    1 * client.service_status(image.ref, root, registry: "ghcr.io") >> status
    out.string.lines == [
      "image: myapp-linux — #{image.ref} — local, in registry\n",
      "floor: ghcr.io/d3mlabs/unreal-engine-build-base@sha256:#{"a" * 64}\n",
      "platform: linux/arm64\n",
      "container: not persisted (persist is off); none in flight\n",
    ]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "container status prints one block per image, blank-line separated, each with its own containers" do
    Given "two pinned images, the persisted one with a running container"
    root = project_root_pinning("linux/amd64", images: { "snappy-linux" => { "persist" => true }, "snappy-server" => {} })
    linux, server = Dev::Deps::LockfileStore.new(dir: root).read.pins.map { |pin| Dev::EnvironmentImage.from_pin(pin) }
    client = client()
    linux_status = Dev::BuildContainer::ServiceStatus.new(
      image_tag: linux.ref, local_image: true, in_registry: true, current_container_name: "dev-linux-ws-aaaa",
      containers: [Dev::BuildContainer::ServiceContainer.new(name: "dev-linux-ws-aaaa", running: true)],
    )
    server_status = Dev::BuildContainer::ServiceStatus.new(
      image_tag: server.ref, local_image: false, in_registry: true, current_container_name: "dev-server-ws-bbbb", containers: [],
    )
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerStatusCommand.new(ui: RecordingUi.new, container_client: client, out: out).call(args: no_args, context: project(root: root))

    Then
    _ * client.service_status(linux.ref, root, registry: "ghcr.io") >> linux_status
    _ * client.service_status(server.ref, root, registry: "ghcr.io") >> server_status
    out.string == "image: snappy-linux — #{linux.ref} — local, in registry\n" \
      "floor: #{linux.floor_ref}\n" \
      "platform: linux/amd64\n" \
      "container: dev-linux-ws-aaaa — running\n" \
      "\n" \
      "image: snappy-server — #{server.ref} — in registry, not local (dev container up pulls it)\n" \
      "floor: #{server.floor_ref}\n" \
      "platform: linux/amd64\n" \
      "container: not persisted (persist is off); none in flight\n"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "container status renders the image line: #{description}" do
    Given "an image #{description}, pinned by a persisted project"
    context = pinned_project(persist: true)
    image = pinned(context.project!.root).first
    status = status(image, local: local, registry: registry, containers: [])
    client = client()
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerStatusCommand.new(ui: RecordingUi.new, container_client: client, out: out).call(args: no_args, context: context)

    Then
    _ * client.service_status(image.ref, context.project!.root, registry: "ghcr.io") >> status
    _ * client.prefix_volume >> "dev-linuxbrew-jp"
    status_lines(out).first.end_with?(" — #{rendered}\n")
    status_lines(out).first.start_with?("image: myapp-linux — ghcr.io/d3mlabs/myapp-linux:")

    Where
    description                      | local | registry | rendered
    "local and published"            | true  | true     | "local, in registry"
    "local only"                     | true  | false    | "local, not in registry"
    "published, not pulled"          | false | true     | "in registry, not local (dev container up pulls it)"
    "nowhere"                        | false | false    | "not built (dev container up builds it)"
    "local, registry unknown"        | true  | nil      | "local, registry unknown (gh auth login)"
    "nowhere known"                  | false | nil      | "not local, registry unknown (gh auth login)"
  end

  test "container status renders the persisted container: #{description}" do
    Given "a persisted project whose containers are #{description}"
    context = pinned_project(persist: true)
    image = pinned(context.project!.root).first
    status = status(image, local: true, registry: true, containers: containers)
    client = client()
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerStatusCommand.new(ui: RecordingUi.new, container_client: client, out: out).call(args: no_args, context: context)

    Then
    _ * client.service_status(image.ref, context.project!.root, registry: "ghcr.io") >> status
    _ * client.prefix_volume >> "dev-linuxbrew-jp"
    status_lines(out).drop(1) == expected

    Where
    description             | containers                                                   | expected
    "absent"                | []                                                           | ["container: none (dev container up creates it)\n"]
    "running"               | [[CURRENT, true]]                                            | ["container: #{CURRENT} — running\n"]
    "stopped"               | [[CURRENT, false]]                                           | ["container: #{CURRENT} — stopped (dev container up restarts it warm)\n"]
    "running, on this user's prefix volume" | [[CURRENT, true, "dev-linuxbrew-jp"]]            | ["container: #{CURRENT} — running, prefix dev-linuxbrew-jp\n"]
    "stopped, on this user's prefix volume" | [[CURRENT, false, "dev-linuxbrew-jp"]]           | ["container: #{CURRENT} — stopped, prefix dev-linuxbrew-jp (dev container up restarts it warm)\n"]
    "stopped, on the legacy prefix volume"  | [[CURRENT, false, "dev-linuxbrew"]]              | ["container: #{CURRENT} — stopped, prefix dev-linuxbrew — not this user's, dev-linuxbrew-jp (dev container up recreates it)\n"]
    "current plus a stale"  | [["dev-myapp-linux-abc-content-old", false], [CURRENT, true]] | ["container: #{CURRENT} — running\n", "stale: dev-myapp-linux-abc-content-old — stopped (dev container up removes it)\n"]
    "only a stale one"      | [["dev-myapp-linux-abc-content-old", true]] | ["container: none (dev container up creates it)\n", "stale: dev-myapp-linux-abc-content-old — running (dev container up removes it)\n"]
  end

  test "container status on a non-persisted project reports the --rm runs in flight: #{description}" do
    Given "a non-persisted project with #{description}"
    context = pinned_project(persist: false)
    image = pinned(context.project!.root).first
    status = status(image, local: true, registry: true, containers: containers)
    client = client()
    out = StringIO.new

    When
    Dev::Cli::Builtins::ContainerStatusCommand.new(ui: RecordingUi.new, container_client: client, out: out).call(args: no_args, context: context)

    Then
    _ * client.service_status(image.ref, context.project!.root, registry: "ghcr.io") >> status
    _ * client.prefix_volume >> "dev-linuxbrew-jp"
    status_lines(out).drop(1) == expected

    Where
    description      | containers                | expected
    "nothing"        | []                        | ["container: not persisted (persist is off); none in flight\n"]
    "a run going"    | [["dev-myapp-x", true]]   | ["container: not persisted (persist is off); in flight: dev-myapp-x\n"]
  end

  # --- exec -------------------------------------------------------------------

  test "container exec hands the process to docker exec -i in the mounted checkout: the preserved names valueless on argv, valued in the env, an unset one left out" do
    Given "a persisted pin whose container is running, and a process env holding two of the three names asked for"
    context = pinned_project(persist: true)
    root = context.project!.root
    name = service_name(root)
    engine = engine_running(name)
    command = exec_command(engine, env: { "GH_TOKEN" => "ghs_secret", "PATH" => "/opt/bin", "HOME" => "/home/runner" })

    When "exec'ing with the allowlist in both spellings"
    command.call(args: parsed_args(command, ["--preserve-env=GH_TOKEN,CURSOR_API_KEY", "--preserve-env", "PATH", "--", "cursor-agent", "acp"]), context:)

    Then "one handover: -i, the two names present here, the checkout as workdir, the container, the command word for word; the values ride the env alone"
    engine.execs == [[
      "exec", "-i", "-e", "GH_TOKEN", "-e", "PATH", "-w", Dev::BuildContainer.workspace_path(root), name, "cursor-agent", "acp",
    ]]
    engine.exec_envs == [{ "GH_TOKEN" => "ghs_secret", "PATH" => "/opt/bin" }]
    engine.runs.empty?
  end

  test "container exec with no --preserve-env names nothing: the container's own environment stands" do
    Given "a persisted pin whose container is running"
    context = pinned_project(persist: true)
    root = context.project!.root
    name = service_name(root)
    engine = engine_running(name)
    command = exec_command(engine, env: { "GH_TOKEN" => "ghs_secret" })

    When
    command.call(args: parsed_args(command, ["--", "sh", "-c", "id -u"]), context:)

    Then
    engine.execs == [["exec", "-i", "-w", Dev::BuildContainer.workspace_path(root), name, "sh", "-c", "id -u"]]
    engine.exec_envs == [{}]
  end

  test "container exec --image enters the named image's container when several persist one" do
    Given "two persisted pins, both containers running"
    root = project_root_pinning("linux/amd64", images: { "snappy-linux" => { "persist" => true }, "snappy-server" => { "persist" => true } })
    @roots << root
    server = pinned(root).find { |image| image.name == "snappy-server" }
    name = Dev::BuildContainer.service_container_name(server.ref, root)
    engine = engine_running(name)
    command = exec_command(engine)

    When
    command.call(args: parsed_args(command, ["--image", "snappy-server", "--", "true"]), context: project(root: root))

    Then "the server image's container is the one entered"
    engine.execs.size == 1
    engine.execs.first.include?(name)
  end

  test "container exec refuses a command line with #{description}, before docker is touched" do
    Given "a persisted pin and the words #{words.inspect}"
    context = pinned_project(persist: true)
    engine = FakeContainerEngine.new
    command = exec_command(engine)

    When
    command.call(args: parsed_args(command, words), context:)

    Then
    e = raises error
    e.message.include?(fragment)
    engine.captures.empty?
    engine.execs.empty?

    Where
    description                       | words                                        | error                                                             | fragment
    "no terminator"                   | []                                           | Dev::Cli::Builtins::ContainerExecCommand::NoCommandError          | "name one after `--`"
    "nothing after the terminator"    | ["--preserve-env=GH_TOKEN", "--"]            | Dev::Cli::Builtins::ContainerExecCommand::NoCommandError          | "no command to run"
    "a word before the terminator"    | ["sh", "--", "ls"]                           | Dev::Cli::Builtins::ContainerExecCommand::UnexpectedArgumentError | "unexpected argument 'sh'"
    "an env entry that is not a name" | ["--preserve-env=GH_TOKEN,A=b", "--", "sh"]  | Dev::Cli::Builtins::ContainerExecCommand::MalformedEnvNameError   | "\"A=b\" is not a variable name"
    "an empty env entry"              | ["--preserve-env=,GH_TOKEN", "--", "sh"]     | Dev::Cli::Builtins::ContainerExecCommand::MalformedEnvNameError   | "\"\" is not a variable name"
  end

  test "container exec refuses when there is no container to enter: #{description}" do
    Given "a lock pinning #{images.keys.join(" and ")}, and the words #{words.inspect}"
    root = project_root_pinning("linux/amd64", images: images)
    @roots << root
    engine = FakeContainerEngine.new
    command = exec_command(engine)

    When
    command.call(args: parsed_args(command, words), context: project(root: root))

    Then
    e = raises error
    e.message.include?(fragment)
    engine.execs.empty?

    Where
    description                               | images         | words                                    | error                                                           | fragment
    "no image persists one"                   | NONE_PERSISTED | ["--", "sh"]                             | Dev::Cli::Builtins::ContainerExecCommand::NoPersistedImageError | "no image of this project persists a container (`persist` is off for: myapp-linux)"
    "two persist one and --image names none"  | BOTH_PERSISTED | ["--", "sh"]                             | Dev::Cli::Builtins::ContainerExecCommand::AmbiguousImageError   | "2 images persist a container: snappy-linux, snappy-server — name one with --image"
    "--image names one that does not persist" | ONE_PERSISTED  | ["--image", "snappy-server", "--", "sh"] | Dev::Cli::Builtins::ContainerExecCommand::NoPersistedImageError | "snappy-server does not persist a container"
    "--image names one the lock does not pin" | ONE_PERSISTED  | ["--image", "bogus", "--", "sh"]         | Dev::Cli::ProjectImages::UnknownImageError                      | "no image named `bogus`"
  end

  test "container exec on a host provisioned from the image refuses: the image's commands run here, there is no container" do
    Given "a persisted pin on a host whose marker is the image"
    context = pinned_project(persist: true)
    root = context.project!.root
    image = pinned(root).first
    engine = FakeContainerEngine.new
    command = exec_command(engine, host_rule: rule(marker: marker_for(root, image)))

    When
    command.call(args: parsed_args(command, ["--", "sh"]), context:)

    Then "refused by the host rule's reason, with no probe of the engine"
    e = raises Dev::Cli::Builtins::ContainerExecCommand::NativeHostError
    e.message.include?("this host was provisioned from myapp-linux@#{image.short_digest} — myapp-linux's commands run here")
    engine.captures.empty?
    engine.execs.empty?
  end

  test "container exec refuses a container that is not up (#{state}) and names dev up as the remedy" do
    Given "a persisted pin whose container inspect answers #{answer.inspect}"
    context = pinned_project(persist: true)
    root = context.project!.root
    name = service_name(root)
    engine = FakeContainerEngine.new(capture_result: answer)
    command = exec_command(engine)

    When
    command.call(args: parsed_args(command, ["--", "sh"]), context:)

    Then
    e = raises Dev::Cli::Builtins::ContainerExecCommand::ContainerNotUpError
    e.message == "myapp-linux's container is not up (#{name}) — `dev up` brings it up"
    engine.captures == [["container", "inspect", "-f", "{{.State.Running}}", name]]
    engine.execs.empty?

    Where
    state     | answer
    "absent"  | ""
    "stopped" | "false\n"
  end

  private

  def client
    Dev::BuildContainer.new(ui: RecordingUi.new, engine: FakeContainerEngine.new)
  end

  # The exec verb over a client on +engine+, reading +env+ as the process's.
  def exec_command(engine, env: {}, host_rule: rule)
    client = Dev::BuildContainer.new(ui: RecordingUi.new, engine: engine, host_os: "linux")
    Dev::Cli::Builtins::ContainerExecCommand.new(ui: RecordingUi.new, container_client: client, out: StringIO.new, host_rule:, env:)
  end

  # An engine whose `container inspect` reports +name+ running and nothing else.
  def engine_running(name)
    FakeContainerEngine.new(capture_result: ->(args) { args.last == name && args.include?("{{.State.Running}}") ? "true\n" : "" })
  end

  # The name `dev up` gives the checkout's one persisted image's container.
  def service_name(root)
    Dev::BuildContainer.service_container_name(pinned(root).first.ref, root)
  end

  # A project context over +root+ (a checkout, or a path nothing reads).
  def project(root: ROOT, engine: nil)
    Dev::Cli::ExecutionContext.new(
      ui: typed_mock(Dev::Ui),
      project: Dev::Cli::ProjectContext.new(name: "TestProject", root: root, engine: engine),
    )
  end

  # The workspace the install is handed: the checkout, mounted.
  def canned_workspace
    responds_with(:description, "the checkout, mounted")
  end

  # The pinned image an install is handed, matched by name.
  def named(image_name)
    responds_with(:name, image_name)
  end

  # A project over a real checkout whose lock pins one `myapp-linux` in the
  # given shape; the checkout is removed in teardown.
  def pinned_project(persist:, volumes: [], run_env: {}, engine: nil)
    metadata = { "persist" => persist }
    metadata["volumes"] = volumes unless volumes.empty?
    metadata["run_env"] = run_env unless run_env.empty?
    root = project_root_pinning("linux/amd64", images: { "myapp-linux" => metadata })
    @roots << root
    project(root: root, engine: engine)
  end

  # A real checkout root whose lock pins its images (dev#277), each on that
  # platform unless its metadata says otherwise; one `myapp-linux` by default.
  def project_root_pinning(docker_platform, images: { "myapp-linux" => {} })
    root = Pathname(Dir.mktmpdir("container-commands"))
    pins = images.map do |name, metadata|
      platform = metadata.fetch("platform", docker_platform)
      Dev::Deps::Dependency.new(
        name: name, integration: :image, group: :project, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
        metadata: {
          "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => platform,
          "platforms" => [platform], "registry" => "ghcr.io/d3mlabs", "apt" => [],
        }.merge(metadata),
      )
    end
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new(pins)))
    root
  end

  # The host rule over a marker (absent by default).
  def rule(marker: nil)
    path = marker || "/nonexistent/dev-environment-marker"
    Dev::Cli::HostRule.new(host_environment: Dev::HostEnvironment.new(path: path))
  end

  # Write under +root+ the marker a host provisioned from +image+ carries.
  def marker_for(root, image)
    path = root / "etc-dev-environment"
    path.write(image.marker)
    path.to_s
  end

  def pinned(root)
    Dev::Deps::LockfileStore.new(dir: root).read.images
      .map { |pin| Dev::EnvironmentImage.from_pin(pin) }
  end

  # The client's answer about +image+: where it is, and its containers as
  # `[name, running, prefix_volume]` rows.
  def status(image, local:, registry:, containers:)
    Dev::BuildContainer::ServiceStatus.new(
      image_tag: image.ref, local_image: local, in_registry: registry, current_container_name: CURRENT,
      containers: containers.map { |name, running, prefix_volume| Dev::BuildContainer::ServiceContainer.new(name:, running:, prefix_volume:) },
    )
  end

  # What `dev container status` printed with the image's own lines (floor,
  # platform) dropped: the image line, then the container lines.
  def status_lines(out)
    out.string.lines.reject { |line| line.start_with?("floor: ", "platform: ") }
  end
end

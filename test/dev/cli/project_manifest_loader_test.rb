# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/command"
require "dev/cli/command_parser"
require "dev/cli/project_manifest"
require "dev/environment_ref"
require "dev/cli/project_manifest_loader"
require "dev/cli/target_declaration_parser"
require "fileutils"
require "stringio"
require "tempfile"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class ProjectManifestLoaderTest < Minitest::Test
  test "#load returns a manifest with name and ProjectCommand objects from dev.yml" do
    Given "a dev.yml file with name and commands"
    tmp = write_dev_yml(<<~YAML)
      name: myproject
      commands:
        up:
          desc: Setup
          run: ./bin/setup.rb
        test:
          run: rspec
    YAML

    When "the manifest is loaded"
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "we get the expected manifest"
    manifest.name == "myproject"
    manifest.commands["up"] == Dev::Cli::ProjectCommand.new(run: "./bin/setup.rb", desc: "Setup", repl: false)
    manifest.commands["test"] == Dev::Cli::ProjectCommand.new(run: "rspec", desc: "(no description)", repl: false)

    Cleanup
    tmp.close!
  end

  test "#load raises ArgumentError when a command is missing run" do
    Given "a dev.yml file with a command without run"
    tmp = write_dev_yml(<<~YAML)
      name: myproject
      commands:
        up:
          desc: Setup but no run
    YAML

    When "loading the manifest"
    build_loader.load(Pathname.new(tmp.path))

    Then "it raises ArgumentError"
    raises ArgumentError

    Cleanup
    tmp.close!
  end

  test "#load parses nested commands into the entry's children" do
    Given "a dev.yml with a runnable test command that nests a unit command"
    tmp = write_dev_yml(<<~YAML)
      name: myproject
      commands:
        test:
          desc: Test suites
          run: ./bin/test.sh
          commands:
            unit:
              run: rspec spec/unit
    YAML

    When "the manifest is loaded"
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the tree is the parsed command heading its children"
    manifest.commands["test"] == Dev::Cli::ProjectCommand.new(
      run: "./bin/test.sh",
      desc: "Test suites",
      children: { "unit" => Dev::Cli::ProjectCommand.new(run: "rspec spec/unit") },
    )

    Cleanup
    tmp.close!
  end

  test "#load names the nested entry when a child is malformed" do
    Given "a dev.yml whose nested child has no body"
    tmp = write_dev_yml(<<~YAML)
      name: myproject
      commands:
        test:
          commands:
            unit:
              desc: nothing to run
    YAML

    When "loading the manifest"
    error = assert_raises(Dev::Cli::CommandParser::MissingBodyError) { build_loader.load(Pathname.new(tmp.path)) }

    Then "the error names the path as typed"
    error.message.include?("'test unit'")

    Cleanup
    tmp.close!
  end

  test "#load with repl flag passes it through to the command" do
    Given "a dev.yml file with repl set"
    tmp = write_dev_yml(<<~YAML)
      name: myproject
      commands:
        console:
          run: ./bin/console
          repl: true
    YAML

    When "the manifest is loaded"
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the command has repl true"
    manifest.commands["console"].repl == true

    Cleanup
    tmp.close!
  end

  test "#load rejects the removed ruby: key at parse time" do
    Given "a dev.yml file still carrying the removed ruby: key"
    tmp = write_dev_yml(<<~YAML)
      name: myproject
      ruby: "4.0.1"
      commands:
        up:
          desc: Setup
          run: ./bin/setup.rb
    YAML

    When "loading the manifest"
    build_loader.load(Pathname.new(tmp.path))

    Then "the stale key is rejected, pointing at the dependencies.rb migration"
    raises Dev::Cli::ProjectManifestLoader::UnsupportedDevYamlRubyError

    Cleanup
    tmp.close!
  end

  test "#load extracts the top-level engine sizing block (dev#307)" do
    Given "a dev.yml declaring the engine floor its build was tuned for"
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      engine:
        cpus: 8
        memory_gib: 24
        disk_gib: 250
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When "the manifest is loaded"
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the sizing rides the manifest as integers"
    manifest.engine == Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24, disk_gib: 250)

    Cleanup
    tmp.close!
  end

  test "#load leaves engine nil when the block is absent, and partial when half-declared" do
    Given "one dev.yml without engine and one declaring only cpus"
    without = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        build:
          run: ./bin/build.sh
    YAML
    partial = write_dev_yml(<<~YAML)
      name: snappy
      engine:
        cpus: 6
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When "the manifests are loaded"
    no_engine = build_loader.load(Pathname.new(without.path)).engine
    partial_engine = build_loader.load(Pathname.new(partial.path)).engine

    Then
    no_engine.nil?
    partial_engine.cpus == 6
    partial_engine.memory_gib.nil?
    partial_engine.disk_gib.nil?

    Cleanup
    without.close!
    partial.close!
  end

  test "#load warns and ignores the retired runner block" do
    Given "a dev.yml still carrying the retired key"
    tmp = write_dev_yml(<<~YAML)
      name: unreal-engine
      runner:
        labels: ue-engine
    YAML
    old_stderr = $stderr
    $stderr = StringIO.new

    When "the manifest is loaded"
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the manifest loads without it, with a retirement warning that names the label's real source"
    manifest.name == "unreal-engine"
    $stderr.string.include?("`runner:` is retired")
    $stderr.string.include?("derives from the repo name")
    !$stderr.string.include?("`name:`")

    Cleanup
    $stderr = old_stderr
    tmp.close!
  end

  test "#load refuses a target's build: and package: — the retired spellings of builder: and packager: — naming each key to rename" do
    Given "a dev.yml still spelling both ports the retired way on one target, and one the current way on another"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d:
          build: ./bin/build
          package: ./bin/zip
        cellbound-3d-editor:
          builder: ./bin/build-editor
          packager: none
    YAML

    When "the manifest is loaded"
    build_loader.load(Pathname.new(tmp.path))

    Then "the load is refused as a retired-keys migration, one line per key, the value unchanged"
    error = raises(Dev::Cli::ProjectManifestLoader::RetiredKeysError)
    error.message.include?("dev.yml carries retired keys")
    error.message.include?("targets.cellbound-3d.build → builder")
    error.message.include?("targets.cellbound-3d.package → packager")
    !error.message.include?("cellbound-3d-editor")

    Cleanup
    tmp.close!
  end

  test "#load refuses the retired port spellings even on a targets: block this dev cannot otherwise read" do
    Given "a block with a packager option this dev predates, under the retired key"
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-steam: { platforms: [win64], package: { archive: { level: 9 } } }
        snappy-mod: { builder: ./bin/build, packager: as-is }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then "the retired key is refused before the block is parsed"
    error = raises(Dev::Cli::ProjectManifestLoader::RetiredKeysError)
    error.message.include?("targets.snappy-steam.package → packager")
    !error.message.include?("snappy-mod")

    Cleanup
    tmp.close!
  end

  test "#load refuses a dev.yml on the retired shape at load, every key with where it went (dev#307, dev#311)" do
    Given "a dev.yml still on the Dockerfile path: the block with its keys, and container: flags, one nested"
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      build:
        container:
          image: snappy-linux
          registry: jpduchesne89
          persist: true
          volumes: ["/e:/ue"]
          run_env: { T: ns/t }
          build_args: { WWISE_EMAIL: audiokinetic/email }
          prewarm: ./bin/prewarm.sh
          resources: { cpus: 8 }
      commands:
        build:
          run: ./bin/build.sh
          container: true
        deploy:
          run: ./bin/deploy.sh
          container: false
        test:
          run: ./bin/test.sh
          commands:
            editor:
              run: ./bin/test-editor.sh
              container: false
    YAML

    When "the manifest is loaded"
    build_loader.load(Pathname.new(tmp.path))

    Then "one error, before any command exists: each key once, in document order, with its migration"
    error = raises(Dev::Cli::ProjectManifestLoader::RetiredKeysError)
    error.message.include?("declare an `image` block in dependencies.rb")
    error.message.include?("build.container.image → delete it")
    error.message.include?("build.container.persist → `persist true`")
    error.message.include?("build.container.volumes → `volume ")
    error.message.include?("build.container.run_env → `run_env ")
    error.message.include?("build.container.build_args → delete it")
    error.message.include?("build.container.prewarm → delete it")
    error.message.include?("build.container.resources → `engine:`")
    error.message.include?("commands.build.container: true → delete it")
    error.message.include?("commands.deploy.container: false → `environment: host`")
    error.message.include?("commands.test.commands.editor.container: false → `environment: host`")
    error.message.index("build.container.image") < error.message.index("commands.deploy.container")

    Cleanup
    tmp.close!
  end

  test "#load refuses an empty build.container block too: the block itself is retired" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      build:
        container: {}
      commands:
        build: { run: ./bin/build.sh }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::RetiredKeysError)
    error.message.include?("build.container → delete the block")

    Cleanup
    tmp.close!
  end

  test "#load refuses a command's runs_on: at load with its environment: replacement, nested commands included (dev#409)" do
    Given "a dev.yml still placing commands by runs_on, one value not even a name"
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        build: { run: ./bin/build.sh, runs_on: snappy-linux }
        deploy: { run: ./bin/deploy.sh, runs_on: host }
        test:
          run: ./bin/test.sh
          commands:
            editor: { run: ./bin/editor.sh, runs_on: true }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then "one message: the key's new name, and each occurrence with its one-line replacement, in document order"
    error = raises(Dev::Cli::ProjectManifestLoader::RetiredKeysError)
    error.message.include?("`runs_on:` is `environment:`")
    error.message.include?("commands.build.runs_on: \"snappy-linux\" → `environment: snappy-linux`")
    error.message.include?("commands.deploy.runs_on: \"host\" → `environment: host`")
    error.message.include?("commands.test.commands.editor.runs_on: true → `environment: <image name> | host`")
    error.message.index("commands.build.runs_on") < error.message.index("commands.deploy.runs_on")
    error.message.index("commands.deploy.runs_on") < error.message.index("commands.test.commands.editor.runs_on")

    Cleanup
    tmp.close!
  end

  test "#load accepts a dev.yml on the new shape: engine at the top level, placement by environment, as unbound references" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      engine: { cpus: 8 }
      commands:
        build: { run: ./bin/build.sh, environment: snappy-linux }
        deploy: { run: ./bin/deploy.sh, environment: host }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.engine.cpus == 8
    manifest.commands["build"].environment == Dev::EnvironmentRef::Image.new(name: "snappy-linux")
    manifest.commands["deploy"].environment == Dev::EnvironmentRef::Host.new
    manifest.commands["build"].placement.nil?

    Cleanup
    tmp.close!
  end

  test "#load parses targets: into the manifest beside the commands, environment: as declared (dev#192)" do
    Given "cellbound-3d's declarations after adoption, minus the keys sibling milestones add"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d-editor:
          desc: Editor
          platforms:
            linux64: { environment: cellbound-3d-linux }
            macos: { environment: host }
        cellbound-3d:
          desc: Client
          platforms: [win64, linux64]
          configs: [dev, release]
          environment: cellbound-3d-linux
        opencell:
          desc: Simulation library
      commands:
        deploy:
          desc: Ship an artifact to a channel
          commands:
            staging: { desc: rsync to the gamebox, targets: [cellbound-3d-win64-dev], run: ./bin/stage }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.targets.keys == ["cellbound-3d-editor", "cellbound-3d", "opencell"]
    manifest.targets["cellbound-3d"].platforms == [Dev::Lifecycle::Platform::Win64, Dev::Lifecycle::Platform::Linux64]
    manifest.targets["cellbound-3d"].configs == [Dev::Lifecycle::Config::Development, Dev::Lifecycle::Config::Release]
    manifest.targets["cellbound-3d"].environment_for(Dev::Lifecycle::Platform::Win64) == Dev::EnvironmentRef::Image.new(name: "cellbound-3d-linux")
    manifest.targets["cellbound-3d-editor"].environment_for(Dev::Lifecycle::Platform::Linux64) == Dev::EnvironmentRef::Image.new(name: "cellbound-3d-linux")
    manifest.targets["cellbound-3d-editor"].environment_for(Dev::Lifecycle::Platform::Macos) == Dev::EnvironmentRef::Host.new
    manifest.targets["opencell"].targets.map(&:name) == ["opencell"]
    manifest.targets["opencell"].environment_for(nil).nil?
    manifest.commands == {}
    manifest.channels.keys == ["staging"]
    manifest.deprecations == []

    Cleanup
    tmp.close!
  end

  test "#load reads a target's environment: map — the retired spelling of the platforms: blocks — as written, with a deprecation line naming the move (dev#877)" do
    Given "cellbound-3d's editor as its dev.yml spelled it before the block form, beside a target spelled the current way"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d-editor:
          platforms: [linux64, macos]
          environment: { linux64: cellbound-3d-linux, macos: host }
          builder: ./bin/build-editor
          deps: [editor, project]
        cellbound-3d:
          platforms: [win64, linux64]
          environment: cellbound-3d-linux
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the map is one block per platform, each carrying the declaration's other edges, and one deprecated: line names the block form"
    manifest.lifecycle_fault.nil?
    manifest.targets["cellbound-3d-editor"].edges == {
      Dev::Lifecycle::Platform::Linux64 => Dev::Lifecycle::TargetEdges.new(
        environment: Dev::EnvironmentRef::Image.new(name: "cellbound-3d-linux"), deps: [:editor, :project], exports: [:project],
      ),
      Dev::Lifecycle::Platform::Macos => Dev::Lifecycle::TargetEdges.new(
        environment: Dev::EnvironmentRef::Host.new, deps: [:editor, :project], exports: [:project],
      ),
    }
    manifest.deprecations.size == 1
    manifest.deprecations.first.start_with?("deprecated: target 'cellbound-3d-editor' spells `environment:` as a map")
    manifest.deprecations.first.include?("platforms: { linux64: { environment: cellbound-3d-linux, … }, macos: { environment: host, … } }")
    manifest.deprecations.first.include?("read until the cleanup release")

    Cleanup
    tmp.close!
  end

  test "#load lifts commands: deploy: out of the command tree as channels when targets are declared (dev#415)" do
    Given "two channels beside a plain command"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d:
          platforms: [win64, linux64]
          configs: [dev, release]
          environment: cellbound-3d-linux
        cellbound-3d-server:
          platforms: [linux64]
          environment: cellbound-3d-linux
      commands:
        test: { run: ./bin/test }
        deploy:
          commands:
            staging:
              desc: rsync to the gamebox
              targets: [cellbound-3d-win64-dev, cellbound-3d-server]
              run: ./bin/stage
              environment: host
            steam:
              targets: [cellbound-3d-release]
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the channels are parsed against the targets; the command tree holds only the plain command"
    manifest.commands.keys == ["test"]
    manifest.channels.keys == ["staging", "steam"]
    manifest.channels["staging"].desc == "rsync to the gamebox"
    manifest.channels["staging"].targets.map(&:name) == ["cellbound-3d-win64-dev", "cellbound-3d-server-linux64"]
    manifest.channels["staging"].publisher ==
      Dev::Lifecycle::PublisherSpec::Script.new(command: "./bin/stage", environment: Dev::EnvironmentRef::Host.new)
    manifest.channels["steam"].targets.map(&:name) == ["cellbound-3d-win64-release", "cellbound-3d-linux64-release"]
    manifest.channels["steam"].publisher == Dev::Lifecycle::PublisherSpec::Integration.new(name: "steam")

    Cleanup
    tmp.close!
  end

  test "#load carries a channel's faults from the parser and the pattern grammar as the lifecycle fault, for `deploy` to refuse with: #{fault}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64] }
      commands:
        deploy:
          #{deploy_yaml}
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the refusal is the parser's own, kept for the verbs; nothing of the lifecycle half parsed"
    manifest.lifecycle_fault.refusal.is_a?(error_class)
    manifest.lifecycle_fault.verbs == ["build", "run", "package", "deploy"]
    manifest.targets == {}
    manifest.channels == {}
    manifest.commands == {}

    Cleanup
    tmp.close!

    Where
    fault                         | deploy_yaml                                                                | error_class
    "a run: on deploy"            | "run: ./bin/deploy"                                                        | Dev::Cli::ChannelParser::DeployBodyError
    "no channels"                 | "desc: Ship"                                                               | Dev::Cli::ChannelParser::NoChannelsError
    "a child without targets:"    | "commands: { staging: { run: ./bin/stage } }"                              | Dev::Cli::ChannelParser::ChannelAcceptsError
    "an environment: without run:" | "commands: { steam: { targets: [cellbound-3d], environment: host } }"     | Dev::Cli::ChannelParser::ChannelEnvironmentError
    "a child with children"       | "commands: { staging: { targets: [cellbound-3d], run: r, commands: {} } }" | Dev::Cli::ChannelParser::ChannelChildrenError
    "a child named help"          | "commands: { help: { targets: [cellbound-3d], run: r } }"                  | Dev::Cli::ChannelParser::ReservedChannelNameError
    "a pattern naming no target"  | "commands: { staging: { targets: [snappy], run: r } }"                     | Dev::Lifecycle::TargetPattern::UnknownTargetError
  end

  test "#load keeps deploy a plain command, children included, in a project without targets" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        deploy:
          desc: Ship
          commands:
            staging: { run: ./bin/stage }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.channels == {}
    manifest.commands["deploy"].children.keys == ["staging"]

    Cleanup
    tmp.close!
  end

  test "#load refuses a channel-shaped deploy child in a project without targets: its patterns have nothing to name" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        deploy:
          commands:
            staging: { targets: [snappy], run: ./bin/stage }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::ChannelWithoutTargetsError)
    error.message.include?("targets:")

    Cleanup
    tmp.close!
  end

  test "#load lifts commands: release: out of the command tree as the release's builds when targets are declared (dev#424)" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d:
          platforms: [win64, linux64]
          configs: [dev, release]
        cellbound-3d-server:
          platforms: [linux64]
      commands:
        test: { run: ./bin/test }
        release:
          desc: Cut a release
          targets: [cellbound-3d-release, cellbound-3d-server]
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.commands.keys == ["test"]
    manifest.release.names == ["cellbound-3d-win64-release", "cellbound-3d-linux64-release", "cellbound-3d-server-linux64"]

    Cleanup
    tmp.close!
  end

  test "#load reads #{form} as every build of every packageable target" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64, linux64], configs: [release] }
        cellbound-3d-editor: { platforms: [win64], packager: none }
      commands:
        #{release_yaml}
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.release.names == ["cellbound-3d-win64-release", "cellbound-3d-linux64-release"]

    Cleanup
    tmp.close!

    Where
    form             | release_yaml
    "`release: {}`"  | "release: {}"
    "`release:`"     | "release:"
  end

  test "#load leaves the release nil when targets are declared but no release: is" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64] }
      commands:
        test: { run: ./bin/t }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.release.nil?

    Cleanup
    tmp.close!
  end

  test "#load carries the release's faults from the parser, the list and the grammar as the lifecycle fault, for `release` to refuse with: #{fault}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64], configs: [dev, release] }
        cellbound-3d-editor: { platforms: [win64], packager: none }
      commands:
        release: #{release_yaml}
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.lifecycle_fault.refusal.is_a?(error_class)
    manifest.lifecycle_fault.verbs == ["build", "run", "package", "release"]
    manifest.release.nil?
    manifest.commands == {}

    Cleanup
    tmp.close!

    Where
    fault                          | release_yaml                                     | error_class
    "a run: on release"            | "{ run: ./bin/release.rb }"                      | Dev::Cli::ReleaseParser::ReleaseBodyError
    "children"                     | "{ commands: { gem: { run: r } } }"              | Dev::Cli::ReleaseParser::ReleaseChildrenError
    "an unknown key"               | "{ targets: [cellbound-3d-release], env: host }" | Dev::Cli::ReleaseParser::UnknownReleaseKeyError
    "targets: not a list"          | "{ targets: cellbound-3d-release }"              | Dev::Cli::ReleaseParser::ReleaseTargetsError
    "a pattern naming two configs" | "{ targets: [cellbound-3d-win64] }"              | Dev::Lifecycle::ReleaseTargets::ConfigNotNamedError
    "a packager: none target"      | "{ targets: [cellbound-3d-editor] }"             | Dev::Lifecycle::ReleaseTargets::NotPackageableError
    "the empty form over configs"  | "{}"                                             | Dev::Lifecycle::ReleaseTargets::ConfigNotNamedError
    "a pattern naming no target"   | "{ targets: [snappy] }"                          | Dev::Lifecycle::TargetPattern::UnknownTargetError
  end

  test "#load keeps release a plain command in a project without targets, and the manifest has no release" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: dev
      commands:
        release:
          desc: Cut a release
          run: ./bin/release.rb
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.release.nil?
    manifest.commands["release"].run == "./bin/release.rb"

    Cleanup
    tmp.close!
  end

  test "#load refuses a release declaration in a project without targets: its patterns have nothing to name" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        release:
          targets: [snappy]
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::ReleaseWithoutTargetsError)
    error.message.include?("targets:")

    Cleanup
    tmp.close!
  end

  test "#load lifts a test: or style: carrying target: out of the command tree as a check when targets are declared; one without stays a command (dev#795)" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-editor: { platforms: [linux64, macos], builder: ./bin/build.sh, run: ./bin/editor.sh, packager: none }
        snappy-tests: { run: ./bin/test.sh, depends_on: [snappy-editor-linux64], deps: [test], packager: none }
      commands:
        test:
          desc: Run the tests
          target: snappy-tests
        style: { run: ./bin/style.sh }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.commands.keys == ["style"]
    manifest.checks.keys == ["test"]
    manifest.checks["test"] == Dev::Lifecycle::TargetPattern.parse("snappy-tests", manifest.targets.values)
    manifest.targets["snappy-tests"].edges_for(nil).depends_on == ["snappy-editor-linux64"]
    manifest.targets["snappy-tests"].edges_for(nil).deps == [:test]
    manifest.lifecycle_fault.nil?

    Cleanup
    tmp.close!
  end

  test "#load carries a check's faults as the lifecycle fault, for the check's verb to refuse with: #{fault}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-editor: { platforms: [linux64, macos], run: ./bin/editor.sh, packager: none }
        snappy-lib: {}
      commands:
        up: { run: ./bin/setup }
        test: #{test_yaml}
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "`test` left the command tree as it would have; the others stay"
    manifest.lifecycle_fault.refusal.is_a?(error_class)
    manifest.lifecycle_fault.verbs == ["build", "run", "package", "test"]
    manifest.checks == {}
    manifest.commands.keys == ["up"]

    Cleanup
    tmp.close!

    Where
    fault                          | test_yaml                                     | error_class
    "target: and run: together"    | "{ target: snappy-editor, run: ./bin/test }"  | Dev::Cli::CheckParser::CheckBodyError
    "a target without run:"        | "{ target: snappy-lib }"                      | Dev::Cli::CheckParser::CheckNotRunnableError
    "a target no declaration spells" | "{ target: snappy }"                        | Dev::Lifecycle::TargetPattern::UnknownTargetError
  end

  test "#load refuses target: on test or style in a project without targets: nothing for the check to run" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        test: { target: snappy-tests }
        style: { target: snappy-format }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::CheckWithoutTargetsError)
    error.message.include?("dev.yml declares `target:` on `test` and `style` but no `targets:`")

    Cleanup
    tmp.close!
  end

  test "#load refuses target: on any command but test and style, at any depth, with or without targets: #{where}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      #{targets_yaml}
      commands:
        lint: { target: snappy-format }
        test:
          commands:
            unit: { target: snappy-tests }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::TargetOnCommandError)
    error.message.include?("dev.yml declares `target:` on 'lint', 'test unit', but only `test` and `style` run a target in a verb's place")

    Cleanup
    tmp.close!

    Where
    where             | targets_yaml
    "with targets"    | "targets: { snappy-tests: { run: ./bin/test.sh, packager: none }, snappy-format: { run: ./bin/f, packager: none } }"
    "without targets" | ""
  end

  test "#load refuses a channel shipping a target the release does not carry: `deploy --release` would find nothing (dev#754)" do
    Given "a release of the client's release config; a channel shipping its dev config"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64], configs: [dev, release] }
      commands:
        release: { targets: [cellbound-3d-release] }
        deploy:
          commands:
            staging: { targets: [cellbound-3d-win64-dev], run: ./bin/stage }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::ChannelOutsideReleaseError)
    error.message == "channel 'deploy staging' ships cellbound-3d-win64-dev, which the release does not carry " \
      "(release.targets: cellbound-3d-win64-release) — add it to `release: { targets: [...] }`, or ship what the release carries"

    Cleanup
    tmp.close!
  end

  test "#load accepts a channel within the release, and a channel beside no release at all" do
    Given
    within = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64, linux64], configs: [dev, release] }
      commands:
        release: { targets: [cellbound-3d-release] }
        deploy:
          commands:
            gh: { targets: [cellbound-3d-win64-release], run: ./bin/stage }
    YAML
    unreleased = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64], configs: [dev, release] }
      commands:
        deploy:
          commands:
            staging: { targets: [cellbound-3d-win64-dev], run: ./bin/stage }
    YAML

    Expect
    build_loader.load(Pathname.new(within.path)).channels.keys == ["gh"]
    build_loader.load(Pathname.new(unreleased.path)).channels.keys == ["staging"]

    Cleanup
    within.close!
    unreleased.close!
  end

  test "#load carries a target's environment: faults from the parser and the target as the lifecycle fault: #{fault}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d:
          platforms: [win64, linux64]
          environment: #{environment_yaml}
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.lifecycle_fault.refusal.is_a?(error_class)
    manifest.targets == {}

    Cleanup
    tmp.close!

    Where
    fault                       | environment_yaml                        | error_class
    "not a name"                | "[cellbound-3d-linux]"                  | Dev::Cli::TargetDeclarationParser::InvalidEnvironmentError
    "a key outside the id set"  | "{ Win64: cellbound-3d-linux }"         | Dev::Cli::TargetDeclarationParser::InvalidEnvironmentError
    "a platform left out"       | "{ win64: cellbound-3d-linux }"         | Dev::Cli::TargetDeclarationParser::InvalidEnvironmentError
  end

  test "#load leaves targets empty when the key is absent, and project build:, run: and package: commands are then plain commands" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        build: { run: ./bin/build.sh }
        run: { run: ./bin/run.sh }
        package: { run: ./bin/package.sh }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.targets == {}
    manifest.commands.keys == ["build", "run", "package"]

    Cleanup
    tmp.close!
  end

  test "#load refuses commands: build:, run: or package: beside targets:, since the verbs are derived (dev#192, dev#754)" do
    Given "a dev.yml half-migrated: targets declared, the old build, run and package commands kept"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64], configs: [dev] }
      commands:
        build: { run: ./bin/build }
        run: { run: ./bin/run }
        package: { run: ./bin/package }
        test: { run: ./bin/test }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then "one message naming every key and what to declare instead"
    error = raises(Dev::Cli::ProjectManifestLoader::DerivedCommandDeclaredError)
    error.message.include?("`commands: build:`, `commands: run:` and `commands: package:`")
    error.message.include?("build, run and package are derived from `targets:`")
    error.message.include?("declare what it ran on the target (`builder:`, `run:`, `packager:`)")

    Cleanup
    tmp.close!
  end

  test "#load refuses a single derived command too, in the singular" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-steam: { platforms: [win64] }
      commands:
        build: { run: ./bin/build.sh }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::DerivedCommandDeclaredError)
    error.message.include?("declares `commands: build:` beside `targets:`, but build is derived")

    Cleanup
    tmp.close!
  end

  test "#load refuses a command named like a build or a pattern over the targets, at any depth (dev#192)" do
    Given "a command named as a target, and a nested one named as a build pattern"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64, linux64], configs: [dev, release] }
        opencell: {}
      commands:
        opencell: { run: ./bin/build-sim.sh }
        ship:
          commands:
            staging: { run: ./bin/stage }
            cellbound-3d-win64: { run: ./bin/stage-win }
        test: { run: ./bin/test }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then "one message listing every offender by path"
    error = raises(Dev::Cli::ProjectManifestLoader::TargetNamedCommandError)
    error.message.include?("'opencell', 'ship cellbound-3d-win64'")
    error.message.include?("`dev build <target>`")
    !error.message.include?("'test'")
    !error.message.include?("'ship staging'")

    Cleanup
    tmp.close!
  end

  test "#load refuses a single build-named command too, in the singular" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-steam: { platforms: [win64] }
      commands:
        snappy-steam-win64: { run: ./bin/build.sh }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    error = raises(Dev::Cli::ProjectManifestLoader::TargetNamedCommandError)
    error.message.include?("names a command like a target: 'snappy-steam-win64'")

    Cleanup
    tmp.close!
  end

  test "#load accepts commands whose names merely share a prefix with a target but spell no build" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        cellbound-3d: { platforms: [win64], configs: [dev] }
      commands:
        cellbound-3d-editor: { run: ./bin/editor }
        s: { run: dev package && dev deploy staging }
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.commands.keys == ["cellbound-3d-editor", "s"]

    Cleanup
    tmp.close!
  end

  test "#load carries the target parser's and the target's own errors unchanged as the lifecycle fault: #{fault}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      targets:
        #{targets_yaml}
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the refusal is the parser's own; `build`, `run` and `package` are the verbs it implies"
    manifest.lifecycle_fault.refusal.is_a?(error_class)
    manifest.lifecycle_fault.verbs == ["build", "run", "package"]
    manifest.targets == {}

    Cleanup
    tmp.close!

    Where
    fault                   | targets_yaml                                       | error_class
    "a reserved suffix"     | "cellbound-3d-win64: { platforms: [win64] }"       | Dev::Lifecycle::TargetDeclaration::ReservedTargetSuffixError
    "an unknown id"         | "cellbound-3d: { platforms: [windows-x64] }"       | Dev::Cli::TargetDeclarationParser::InvalidAxisError
    "a non-mapping entry"   | "cellbound-3d: ./bin/build"                        | Dev::Cli::TargetDeclarationParser::InvalidTargetError
    "a non-mapping block"   | "- cellbound-3d"                                   | Dev::Cli::TargetDeclarationParser::InvalidTargetsError
  end

  # dev#689: a dev.yml is written for the dev of its day and read by the dev
  # of every day before it — dev's own checkout most of all, where the
  # installed dev runs `dev up` on a dev.yml the checkout just extended.
  # The lifecycle half is the half that grows a grammar: a key this dev
  # predates must stop the lifecycle verbs, naming the key, and nothing
  # else — not `up`, not a project command.
  test "#load keeps a `targets:` this dev cannot read as the lifecycle fault and parses every other key: `dev up` still runs (dev#689)" do
    Given "dev's own dev.yml, one archive option ahead of this dev"
    tmp = write_dev_yml(<<~YAML)
      name: dev
      targets:
        dev-core:
          desc: The org-blank tool
          packager: { archive: { files: [bin, lib], level: 9 } }
        dev:
          desc: The deployment
      commands:
        up:
          desc: Setup dev environment
          run: ./bin/setup.rb
        test:
          run: ./bin/test.rb
        deploy:
          commands:
            brew:
              desc: Point the tap at a release
              targets: [dev-core, dev]
        release:
          desc: Cut a release
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then "the fault names the key and the verbs the declaration implies; `deploy` and `release` left the command tree as they would have"
    manifest.lifecycle_fault.message == "target 'dev-core': archive takes format, split, vendor, files, not level"
    manifest.lifecycle_fault.verbs == ["build", "run", "package", "deploy", "release"]
    manifest.targets == {}
    manifest.channels == {}
    manifest.release.nil?
    manifest.commands.keys == ["up", "test"]
    manifest.commands["up"] == Dev::Cli::ProjectCommand.new(run: "./bin/setup.rb", desc: "Setup dev environment")

    Cleanup
    tmp.close!
  end

  test "#load has no lifecycle fault when `targets:` reads, or is absent" do
    Given "a project with readable targets, and one with none"
    with_targets = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-steam: { platforms: [win64] }
    YAML
    without = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        test: { run: ./bin/test }
    YAML

    When
    read = build_loader.load(Pathname.new(with_targets.path))
    none = build_loader.load(Pathname.new(without.path))

    Then
    read.lifecycle_fault.nil?
    read.targets.keys == ["snappy-steam"]
    none.lifecycle_fault.nil?
    none.targets == {}

    Cleanup
    with_targets.close!
    without.close!
  end

  test "#load still refuses commands: build: beside a `targets:` it cannot read — the rule needs only the key" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      targets:
        snappy-steam: { platforms: [win64], packager: { archive: { level: 9 } } }
      commands:
        build: { run: ./bin/build.sh }
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then
    raises Dev::Cli::ProjectManifestLoader::DerivedCommandDeclaredError

    Cleanup
    tmp.close!
  end

  private

  def build_loader
    Dev::Cli::ProjectManifestLoader.new(command_parser: Dev::Cli::CommandParser.new, target_parser: Dev::Cli::TargetDeclarationParser.new)
  end

  test "#load extracts runner_roles: a declaration per key — labels alone is a repo's own role" do
    Given "a dev.yml declaring a farm role"
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      runner_roles:
        ue-farm:
          labels: [ue, gpu]
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.runner_roles == { "ue-farm" => Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu]) }

    Cleanup
    tmp.close!
  end

  test "#load reads a role's group, its workflows and its job identity — the group as a bare name" do
    Given "ai-flow's dev.yml"
    tmp = write_dev_yml(<<~YAML)
      name: ai-flow
      runner_roles:
        agent:
          labels: [ai-ask, ai-edit, ai-split, ai-build, ai-learn]
          group: ai-flow
          workflows: [.github/workflows/ai-commands.yml, .github/workflows/origin-firing.yml]
          job_identity: ai-agent
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.runner_roles == {
      "agent" => Dev::RunnerRole::Declaration.new(
        name: "agent",
        labels: %w[ai-ask ai-edit ai-split ai-build ai-learn],
        group: "ai-flow",
        visibility: "selected",
        workflows: %w[.github/workflows/ai-commands.yml .github/workflows/origin-firing.yml],
        job_identity: "ai-agent",
      ),
    }

    Cleanup
    tmp.close!
  end

  test "#load reads a group as a mapping with its visibility — an open pool" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: ai-flow
      runner_roles:
        orchestrator:
          labels: [ai-orchestrator]
          group: { name: ai-orchestrator, visibility: all }
          workflows: [.github/workflows/ai-commands.yml]
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When
    declaration = build_loader.load(Pathname.new(tmp.path)).runner_roles.fetch("orchestrator")

    Then
    declaration.group == "ai-orchestrator"
    declaration.visibility == "all"
    declaration.workflows == [".github/workflows/ai-commands.yml"]
    declaration.job_identity.nil?

    Cleanup
    tmp.close!
  end

  test "#load reads a role referenced from another project — `from:` alone — as a reference beside the declarations" do
    Given "cellbound-3d's dev.yml, referencing ai-flow's agent role"
    tmp = write_dev_yml(<<~YAML)
      name: cellbound-3d
      runner_roles:
        agent:
          from: d3mlabs/ai-flow
        ue-farm:
          labels: [ue, gpu]
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When
    manifest = build_loader.load(Pathname.new(tmp.path))

    Then
    manifest.runner_roles == {
      "agent" => Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow"),
      "ue-farm" => Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu]),
    }

    Cleanup
    tmp.close!
  end

  test "#load leaves runner_roles empty when the block is absent" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      commands:
        build:
          run: ./bin/build.sh
    YAML

    Expect
    build_loader.load(Pathname.new(tmp.path)).runner_roles == {}

    Cleanup
    tmp.close!
  end

  test "#load refuses a runner role that is #{fault}" do
    Given
    tmp = write_dev_yml(<<~YAML)
      name: snappy
      runner_roles:
      #{body}
      commands:
        build:
          run: ./bin/build.sh
    YAML

    When
    build_loader.load(Pathname.new(tmp.path))

    Then "the parser's refusal surfaces unchanged (the grammar's own cases are RunnerRoleParserTest's)"
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?(name)
    error.message.include?(fragment)

    Cleanup
    tmp.close!

    Where
    fault                          | name    | fragment                                     | body
    "without labels"               | "farm"  | "needs a `labels:` list"                     | "  farm: {}"
    "a reference that also types"  | "agent" | "also declares `labels`"                     | "  agent:\n    from: d3mlabs/ai-flow\n    labels: [a]"
    "a reference to no owner/repo" | "agent" | "is not an owner/repo"                       | "  agent:\n    from: ai-flow"
  end

  def write_dev_yml(content)
    tmp = Tempfile.new(["dev", ".yml"])
    tmp.write(content)
    tmp.flush
    tmp
  end
end

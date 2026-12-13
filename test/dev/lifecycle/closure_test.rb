# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/lifecycle"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ClosureTest < Minitest::Test
  CLOSURE = Dev::Lifecycle::Closure
  KINDS = Dev::Deps::Registry.kinds
  DECLARATION = Dev::Lifecycle::TargetDeclaration
  EDGES = Dev::Lifecycle::TargetEdges
  PLATFORM = Dev::Lifecycle::Platform
  BUILDER = Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
  RUN = Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/test.sh")
  NONE = Dev::Lifecycle::PackagerSpec::None.new

  # satisfactory-mod-base: a library whose own targets consume none of what
  # it exports — the recipe is an identity over a selection, the checks
  # name a private group, the seed check reaches the recipe's exports.
  def recipe_declarations
    [
      DECLARATION.new(name: "satisfactory-mod-base", desc: "The recipe"),
      DECLARATION.new(name: "mod-base-tests", deps: [:shell], launcher: RUN, packager: NONE),
      DECLARATION.new(name: "mod-base-lint", deps: [:shell], launcher: RUN, packager: NONE),
      DECLARATION.new(name: "mod-base-seed-check", depends_on: ["satisfactory-mod-base"], launcher: RUN, packager: NONE),
    ]
  end

  # snappy: a builder declaration over two platforms, a test declaration
  # building on one of its targets, a format declaration naming its own group.
  def snappy_declarations
    [
      DECLARATION.new(name: "snappy-editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos], builder: BUILDER, launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-tests", depends_on: ["snappy-editor-linux64"], deps: [:test], launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-format", deps: [:style], launcher: RUN, packager: NONE),
    ]
  end

  def target(name, declarations)
    Dev::Lifecycle::Target.parse(name, declarations)
  end

  test "groups: a declaration's own deps, and along an edge the dependency's deps and exports — the recipe's INTERFACE case" do
    Given
    declarations = recipe_declarations
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], shell: [], dev: [] })

    Expect "the recipe installs nothing of its own; the checks their group; the seed check reaches the exported root through its edge"
    closure.groups(target("satisfactory-mod-base", declarations)) == []
    closure.groups(target("mod-base-tests", declarations)) == [:shell]
    closure.groups(target("mod-base-lint", declarations)) == [:shell]
    closure.groups(target("mod-base-seed-check", declarations)) == [:project]
    closure.dependencies(target("mod-base-seed-check", declarations)) == [target("satisfactory-mod-base", declarations)]
    closure.dependencies(target("mod-base-tests", declarations)) == []
  end

  test "groups: a builder's default deps flow to the test declaration along the edge, beside the test declaration's own" do
    Given
    declarations = snappy_declarations
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], test: [], style: [] })

    Expect
    closure.groups(target("snappy-editor-linux64", declarations)) == [:build, :project]
    closure.groups(target("snappy-tests", declarations)) == [:test, :build, :project]
    closure.groups(target("snappy-format", declarations)) == [:style]
    closure.dependencies(target("snappy-tests", declarations)) == [target("snappy-editor-linux64", declarations)]
  end

  test "dependencies are transitive and in dependency order, each once; a group reached twice is listed once" do
    Given "app builds on lib; tests build on both, naming lib's target first"
    declarations = [
      DECLARATION.new(name: "lib", builder: BUILDER, exports: [:runtime]),
      DECLARATION.new(name: "app", platforms: [PLATFORM::Linux64], builder: BUILDER, depends_on: ["lib"]),
      DECLARATION.new(name: "tests", depends_on: ["app-linux64", "lib"], deps: [:test], launcher: RUN, packager: NONE),
    ]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { runtime: [], test: [] })

    Expect
    closure.dependencies(target("tests", declarations)) == [target("lib", declarations), target("app-linux64", declarations)]
    closure.groups(target("tests", declarations)) == [:test, :build, :project, :runtime]
    closure.groups(target("app-linux64", declarations)) == [:build, :project, :runtime]
  end

  test "edges are the direct depends_on only, in declaration order — what a build makes first, each by its own edges" do
    Given
    declarations = [
      DECLARATION.new(name: "lib", builder: BUILDER),
      DECLARATION.new(name: "app", platforms: [PLATFORM::Linux64], builder: BUILDER, depends_on: ["lib"]),
      DECLARATION.new(name: "tests", depends_on: ["app-linux64", "lib"], launcher: RUN, packager: NONE),
    ]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: {})

    Expect
    closure.edges(target("tests", declarations)) == [target("app-linux64", declarations), target("lib", declarations)]
    closure.edges(target("app-linux64", declarations)) == [target("lib", declarations)]
    closure.edges(target("lib", declarations)) == []
  end

  test "carries: the targets whose exports this one's shipment carries — resolved as depends_on names are, built on never: not an edge, not in the groups, not in the exports (dev#916)" do
    Given "a tool target carrying two integration targets, each owning its tooling group"
    declarations = [
      DECLARATION.new(name: "dev-core", carries: ["xcode-integration", "wwise-integration"]),
      DECLARATION.new(name: "xcode-integration", deps: [:xcode], exports: [:xcode], packager: NONE),
      DECLARATION.new(name: "wwise-integration", deps: [:wwise], exports: [:wwise], packager: NONE),
    ]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], xcode: [], wwise: [] })
    core = target("dev-core", declarations)

    Expect "the carried targets are named; nothing of them enters the carrier's own closure"
    closure.carries(core) == [target("xcode-integration", declarations), target("wwise-integration", declarations)]
    closure.edges(core) == []
    closure.dependencies(core) == []
    closure.groups(core) == []
    closure.exports(core) == [:project]
    closure.carries(target("xcode-integration", declarations)) == []
  end

  test "a carries: entry the grammar refuses is refused under the declaration's name, as a depends_on: entry is" do
    Given
    declarations = snappy_declarations + [DECLARATION.new(name: "tool", carries: ["snappy"])]

    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], test: [], style: [] })

    Then
    error = raises(CLOSURE::InvalidDependencyError)
    error.message.include?("targets.tool.carries: 'snappy' names no declared target")
  end

  test "exports: what a consumer of the artifact inherits across the release boundary — the declaration's exports and those of the targets it builds on, never its deps" do
    Given "app builds on lib, which exports runtime; tests build on app with a private group"
    declarations = [
      DECLARATION.new(name: "lib", builder: BUILDER, exports: [:runtime]),
      DECLARATION.new(name: "app", platforms: [PLATFORM::Linux64], builder: BUILDER, depends_on: ["lib"], deps: [:build, :tooling]),
      DECLARATION.new(name: "tests", depends_on: ["app-linux64", "lib"], deps: [:test], launcher: RUN, packager: NONE),
    ]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { runtime: [], test: [], tooling: [] })

    Expect
    closure.exports(target("lib", declarations)) == [:runtime]
    closure.exports(target("app-linux64", declarations)) == [:project, :runtime]
    closure.exports(target("tests", declarations)) == [:project, :runtime]
  end

  test "platforms_by_group: a target's own deps at its platform, a group reached along an edge at the exporter's — a cross edge fetches the tool's groups for the tool's platform (dev#878)" do
    Given "the win64 app running the linux64 pak tool, which exports its runtime group; the root group is both the app's and the tool's"
    pak_tool = DECLARATION.new(name: "pak-tool", platforms: [PLATFORM::Linux64], builder: BUILDER, exports: [:project, :pak_runtime])
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64, PLATFORM::Linux64], builder: BUILDER, depends_on: ["pak-tool-linux64"])
    declarations = [pak_tool, app]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], pak_runtime: [] })

    Expect "the groups both sides name at both platforms, the app's first; the tool's runtime at linux64 only"
    closure.platforms_by_group(target("app-win64", declarations)) == {
      build: [PLATFORM::Win64, PLATFORM::Linux64], project: [PLATFORM::Win64, PLATFORM::Linux64], pak_runtime: [PLATFORM::Linux64],
    }
    closure.platforms_by_group(target("app-linux64", declarations)) == {
      build: [PLATFORM::Linux64], project: [PLATFORM::Linux64], pak_runtime: [PLATFORM::Linux64],
    }
    closure.platforms_by_group(target("pak-tool-linux64", declarations)) == { build: [PLATFORM::Linux64], project: [PLATFORM::Linux64] }
    closure.groups(target("app-win64", declarations)) == closure.platforms_by_group(target("app-win64", declarations)).keys
  end

  test "platforms_by_group: a platform-less target's own groups carry no platform, and those it reaches along an edge carry the edge's target's (dev#839)" do
    Given
    declarations = snappy_declarations
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], test: [], style: [] })

    Expect
    closure.platforms_by_group(target("snappy-tests", declarations)) == { test: [], build: [PLATFORM::Linux64], project: [PLATFORM::Linux64] }
    closure.platforms_by_group(target("snappy-format", declarations)) == { style: [] }
  end

  # The plan's app-tests: one environment per platform, each platform's
  # deps naming its own SDK group, each building on its own platform's
  # app, written as the `platforms:` map.
  def per_platform_declarations
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64, PLATFORM::Linux64], builder: BUILDER, exports: [:project, :runtime])
    tests = DECLARATION.new(
      name: "app-tests",
      builder: BUILDER,
      launcher: RUN,
      packager: NONE,
      platforms: {
        PLATFORM::Win64 => EDGES.new(deps: [:build, :project, :test, :sdk_win], exports: [:project], depends_on: ["app-win64"]),
        PLATFORM::Linux64 => EDGES.new(deps: [:build, :project, :test, :sdk_linux], exports: [:project], depends_on: ["app-linux64"]),
      },
    )
    [app, tests]
  end

  test "edges are per platform: each target of a platforms: map resolves its own block's deps and depends_on (dev#877)" do
    Given
    declarations = per_platform_declarations
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], test: [], sdk_win: [], sdk_linux: [], runtime: [] })

    Expect "win64 reaches the Windows SDK and app-win64, linux64 the Linux SDK and app-linux64, neither the other's"
    closure.groups(target("app-tests-win64", declarations)) == [:build, :project, :test, :sdk_win, :runtime]
    closure.groups(target("app-tests-linux64", declarations)) == [:build, :project, :test, :sdk_linux, :runtime]
    closure.dependencies(target("app-tests-win64", declarations)) == [target("app-win64", declarations)]
    closure.dependencies(target("app-tests-linux64", declarations)) == [target("app-linux64", declarations)]
    closure.edges(target("app-tests-win64", declarations)) == [target("app-win64", declarations)]
    closure.exports(target("app-tests-win64", declarations)) == [:project, :runtime]
  end

  test "exports differing per platform are the platform's: a consumer of the macos editor inherits the editor group, of the linux64 one only the root" do
    Given "cellbound-3d's editor, exporting its Mac-only group from the macos block"
    editor = DECLARATION.new(
      name: "cellbound-3d-editor",
      builder: BUILDER,
      platforms: {
        PLATFORM::Linux64 => EDGES.new(deps: [:build, :project], exports: [:project]),
        PLATFORM::Macos => EDGES.new(deps: [:editor, :project], exports: [:project, :editor]),
      },
    )
    check = DECLARATION.new(name: "editor-check", depends_on: ["cellbound-3d-editor-macos"], deps: [:asset], launcher: RUN, packager: NONE)
    declarations = [editor, check]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], editor: [], asset: [] })

    Expect
    closure.exports(target("cellbound-3d-editor-linux64", declarations)) == [:project]
    closure.exports(target("cellbound-3d-editor-macos", declarations)) == [:project, :editor]
    closure.groups(target("editor-check", declarations)) == [:asset, :editor, :project]
  end

  test "a group a platform's block names that the lock does not declare is refused naming the block" do
    Given
    declarations = [DECLARATION.new(
      name: "app-tests",
      platforms: { PLATFORM::Win64 => EDGES.new(deps: [:test]), PLATFORM::Linux64 => EDGES.new(deps: [:tset]) },
    )]

    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { test: [] })

    Then
    error = raises(CLOSURE::UnknownGroupError)
    error.message.include?("targets.app-tests.platforms.linux64.deps names group 'tset', which the lock does not declare")
  end

  test "a flat declaration over several platforms is reported once, by its name, as before the map form" do
    When
    CLOSURE.new(declarations: [DECLARATION.new(name: "app", platforms: [PLATFORM::Win64, PLATFORM::Linux64], deps: [:tset])], kinds: KINDS, lock_groups: { test: [] })

    Then
    error = raises(CLOSURE::UnknownGroupError)
    error.message.include?("targets.app.deps names group 'tset'")
  end

  test "a cycle through one platform's block is reported with the platform segments, as targets spell them" do
    Given "tool-win64 builds on app-win64, which builds on tool-win64; the linux64 blocks are acyclic"
    declarations = [
      DECLARATION.new(
        name: "app",
        platforms: { PLATFORM::Win64 => EDGES.new(depends_on: ["tool-win64"]), PLATFORM::Linux64 => EDGES.new },
      ),
      DECLARATION.new(
        name: "tool",
        platforms: { PLATFORM::Win64 => EDGES.new(depends_on: ["app-win64"]), PLATFORM::Linux64 => EDGES.new },
      ),
    ]

    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: {})

    Then
    error = raises(CLOSURE::DependencyCycleError)
    error.message.include?("`depends_on:` forms a cycle: app-win64 → tool-win64 → app-win64")
  end

  test "the root and toolchain groups are admitted whether or not the lock pins anything in them: a builder's default always binds" do
    Given
    declarations = [DECLARATION.new(name: "app", builder: BUILDER)]

    Expect
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: {}).groups(target("app", declarations)) == [:build, :project]
  end

  test "a #{key} naming a group the lock does not declare is refused at construction, listing the groups and the fix" do
    When
    CLOSURE.new(declarations: [DECLARATION.new(name: "mod-base-tests", **{ key => [:shel] })], kinds: KINDS, lock_groups: { shell: [], dev: [] })

    Then
    error = raises(CLOSURE::UnknownGroupError)
    error.message.include?("targets.mod-base-tests.#{key} names group 'shel', which the lock does not declare")
    error.message.include?("(the groups are: project, build, shell, dev)")
    error.message.include?("`dev deps update`")

    Where
    key
    :deps
    :exports
  end

  test "several unknown groups are listed together, in the plural" do
    When
    CLOSURE.new(declarations: [DECLARATION.new(name: "app", deps: [:a, :shell, :b])], kinds: KINDS, lock_groups: { shell: [] })

    Then
    error = raises(CLOSURE::UnknownGroupError)
    error.message.include?("targets.app.deps names groups 'a', 'b', which the lock does not declare")
  end

  test "a closure holding #{tool} pins and no #{interpreter} is refused at construction, naming where the lock's #{interpreter} is (dev#823)" do
    Given "the formatter's group holds the tool pins; the interpreter sits in the root group the declaration did not name"
    declarations = [DECLARATION.new(name: "snappy-format", deps: [:style], launcher: RUN, packager: NONE)]

    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [:ruby, :python, :image], style: [tool] })

    Then
    error = raises(CLOSURE::MissingInterpreterError)
    error.message.include?("targets.snappy-format consumes group 'style', whose #{tool} pins install under a `#{interpreter}` pin")
    error.message.include?("no group in its closure (style) pins one")
    error.message.include?("the lock's #{interpreter} is in 'project'")
    error.message.include?("declare the #{interpreter} in 'style', or add 'project' to `deps:`")

    Where
    tool     | interpreter
    :pip     | :python
    :bundler | :ruby
  end

  test "a closure holding pip pins when the lock has no python at all is refused naming the declaration to add" do
    When
    CLOSURE.new(declarations: [DECLARATION.new(name: "lint", deps: [:style], launcher: RUN, packager: NONE)], kinds: KINDS, lock_groups: { style: [:pip] })

    Then
    error = raises(CLOSURE::MissingInterpreterError)
    error.message.include?("the lock pins no python")
    error.message.include?("declare `python \"<minor>\"` in 'style'")
  end

  test "the interpreter satisfies the rule from any group in the closure: #{description}" do
    Expect "construction succeeds"
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups:).groups(target(name, declarations)) == groups

    Where
    description | declarations | lock_groups | name | groups
    "declared in the tool's own group" | [DECLARATION.new(name: "snappy-format", deps: [:style], launcher: RUN, packager: NONE)] | { project: [:ruby], style: [:python, :pip] } | "snappy-format" | [:style]
    "named beside it in deps" | [DECLARATION.new(name: "snappy-format", deps: [:project, :style], launcher: RUN, packager: NONE)] | { project: [:ruby, :python], style: [:pip] } | "snappy-format" | [:project, :style]
    "reached along an edge" | [DECLARATION.new(name: "app", builder: BUILDER), DECLARATION.new(name: "tests", depends_on: ["app"], deps: [:test], launcher: RUN, packager: NONE)] | { project: [:python], test: [:pip] } | "tests" | [:test, :build, :project]
    "no tool pins: nothing to satisfy" | [DECLARATION.new(name: "mod-base-lint", deps: [:shell], launcher: RUN, packager: NONE)] | { project: [:python], shell: [:brew] } | "mod-base-lint" | [:shell]
  end

  test "a bare depends_on: name from a target with a platform is the same-platform target, in the flat form and in a platforms: block alike (dev#878)" do
    Given "app over two platforms building on lib, bare; tests' blocks each naming app bare"
    lib = DECLARATION.new(name: "lib", platforms: [PLATFORM::Win64, PLATFORM::Linux64], builder: BUILDER, exports: [:runtime])
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64, PLATFORM::Linux64], builder: BUILDER, depends_on: ["lib"])
    tests = DECLARATION.new(
      name: "app-tests",
      launcher: RUN,
      packager: NONE,
      platforms: { PLATFORM::Win64 => EDGES.new(deps: [:test], depends_on: ["app"]), PLATFORM::Linux64 => EDGES.new(deps: [:test], depends_on: ["app"]) },
    )
    declarations = [lib, app, tests]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], test: [], runtime: [] })

    Expect "each platform's edge lands on its own platform's target, transitively"
    closure.edges(target("app-win64", declarations)) == [target("lib-win64", declarations)]
    closure.edges(target("app-linux64", declarations)) == [target("lib-linux64", declarations)]
    closure.dependencies(target("app-tests-win64", declarations)) == [target("lib-win64", declarations), target("app-win64", declarations)]
    closure.dependencies(target("app-tests-linux64", declarations)) == [target("lib-linux64", declarations), target("app-linux64", declarations)]
    closure.groups(target("app-tests-linux64", declarations)) == [:test, :build, :project, :runtime]
  end

  test "a qualified depends_on: name of another platform is that target — a cross edge, a build-host tool the build runs (dev#878)" do
    Given "the plan's pak tool: linux64 only, run by the win64 and linux64 app builds alike"
    pak_tool = DECLARATION.new(name: "pak-tool", platforms: [PLATFORM::Linux64], builder: BUILDER, exports: [:pak])
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Win64, PLATFORM::Linux64], builder: BUILDER, depends_on: ["pak-tool-linux64"])
    declarations = [pak_tool, app]
    closure = CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], pak: [] })

    Expect
    closure.edges(target("app-win64", declarations)) == [target("pak-tool-linux64", declarations)]
    closure.edges(target("app-linux64", declarations)) == [target("pak-tool-linux64", declarations)]
    closure.groups(target("app-win64", declarations)) == [:build, :project, :pak]
  end

  test "a bare depends_on: name with no same-platform target is refused naming the targets to pick: #{fault}" do
    Given "the editor over linux64 and macos, named bare"
    editor = DECLARATION.new(name: "snappy-editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos], builder: BUILDER)
    declarations = [editor, consumer]

    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [] })

    Then
    error = raises(CLOSURE::AmbiguousDependencyError)
    error.message.include?("#{subject}.depends_on: 'snappy-editor' omits a declared axis")
    error.message.include?("snappy-editor-linux64, snappy-editor-macos")
    error.message.include?("name one fully")
    error.message.include?(clause)

    Where
    fault | consumer | subject | clause
    "a platform-less consumer (dev#816)" | DECLARATION.new(name: "snappy-tests", depends_on: ["snappy-editor"], launcher: RUN, packager: NONE) | "targets.snappy-tests" | "a bare name is the same-platform target, and 'snappy-tests' has no platform"
    "a consumer on a platform the dependency lacks" | DECLARATION.new(name: "snappy-tests", platforms: [PLATFORM::Win64], depends_on: ["snappy-editor"], launcher: RUN, packager: NONE) | "targets.snappy-tests" | "a bare name is the same-platform target, and 'snappy-editor' has no win64 target"
    "one block of a map lacking it" | DECLARATION.new(name: "snappy-tests", platforms: { PLATFORM::Macos => EDGES.new(depends_on: ["snappy-editor"]), PLATFORM::Win64 => EDGES.new(depends_on: ["snappy-editor"], deps: [:build]) }, launcher: RUN, packager: NONE) | "targets.snappy-tests.platforms.win64" | "'snappy-editor' has no win64 target"
  end

  test "a platform-less consumer naming a one-platform dependency bare is refused too: the one target is spelled, in the singular" do
    Given "the editor over linux64 alone, named bare from a check with no platform"
    editor = DECLARATION.new(name: "snappy-editor", platforms: [PLATFORM::Linux64], builder: BUILDER)
    tests = DECLARATION.new(name: "snappy-tests", depends_on: ["snappy-editor"], launcher: RUN, packager: NONE)

    When
    CLOSURE.new(declarations: [editor, tests], kinds: KINDS, lock_groups: { project: [], build: [] })

    Then
    error = raises(CLOSURE::AmbiguousDependencyError)
    error.message.include?("targets.snappy-tests.depends_on: 'snappy-editor' omits a declared axis: it is a pattern over 1 target (snappy-editor-linux64)")
    error.message.include?("a bare name is the same-platform target, and 'snappy-tests' has no platform")
  end

  test "a bare depends_on: name is never read across the config axis: a dependency declaring configs is named with one" do
    Given "app with configs, named bare from a target on its platform"
    app = DECLARATION.new(name: "app", platforms: [PLATFORM::Linux64], configs: [Dev::Lifecycle::Config::Development, Dev::Lifecycle::Config::Release], builder: BUILDER)
    tests = DECLARATION.new(name: "app-tests", platforms: [PLATFORM::Linux64], depends_on: ["app"], launcher: RUN, packager: NONE)

    When
    CLOSURE.new(declarations: [app, tests], kinds: KINDS, lock_groups: { project: [], build: [] })

    Then
    error = raises(CLOSURE::AmbiguousDependencyError)
    error.message.include?("targets.app-tests.depends_on: 'app' omits a declared axis: it is a pattern over 2 targets (app-linux64-dev, app-linux64-release)")
    !error.message.include?("same-platform")
  end

  test "a depends_on: entry the grammar refuses is refused under the declaration's name: #{entry}" do
    Given
    declarations = snappy_declarations + [DECLARATION.new(name: "tests", depends_on: [entry], launcher: RUN, packager: NONE)]

    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [], test: [], style: [] })

    Then
    error = raises(CLOSURE::InvalidDependencyError)
    error.message.include?("targets.tests.depends_on:")
    error.message.include?(clause)

    Where
    entry                        | clause
    "snappy"                     | "'snappy' names no declared target"
    "snappy-editor-win64"        | "does not declare platform 'win64'"
    "snappy-editor-linux64-dev"  | "declares no configs"
    "snappy-format-extra"        | "'extra' follows the target's segments"
  end

  test "a depends_on: cycle is refused naming the path: #{fault}" do
    When
    CLOSURE.new(declarations:, kinds: KINDS, lock_groups: { project: [], build: [] })

    Then
    error = raises(CLOSURE::DependencyCycleError)
    error.message.include?("`depends_on:` forms a cycle: #{path}")

    Where
    fault              | declarations                                                                                                                                                                         | path
    "two declarations" | [DECLARATION.new(name: "a", depends_on: ["b"]), DECLARATION.new(name: "b", depends_on: ["a"])]                                                                                       | "a → b → a"
    "a self edge"      | [DECLARATION.new(name: "a", platforms: [PLATFORM::Linux64, PLATFORM::Macos], depends_on: ["a-linux64"])]                                                                             | "a-linux64 → a-linux64"
    "three, closing on the second" | [DECLARATION.new(name: "a", depends_on: ["b"]), DECLARATION.new(name: "b", depends_on: ["c"]), DECLARATION.new(name: "c", depends_on: ["b"])] | "b → c → b"
  end

  test "a target of a declaration the closure was not built over is refused, whichever relation is asked: #{relation}" do
    Given
    closure = CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [] })
    foreign = Dev::Lifecycle::Target.new(declaration: DECLARATION.new(name: "snappy"))

    When
    closure.public_send(ask, foreign)

    Then
    error = raises(CLOSURE::ForeignTargetError)
    error.message.include?("target 'snappy' is not among the declarations this closure was built over")
    error.message.include?("satisfactory-mod-base, mod-base-tests, mod-base-lint, mod-base-seed-check")

    Where
    ask      | relation
    :groups  | "the groups it installs"
    :carries | "what it carries"
  end

  test "closures are values: the declarations and the groups they were resolved against" do
    Expect
    CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [] }) == CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [] })
    CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [] }) != CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [], dev: [] })
    CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [] }).hash == CLOSURE.new(declarations: recipe_declarations, kinds: KINDS, lock_groups: { shell: [] }).hash
  end
end

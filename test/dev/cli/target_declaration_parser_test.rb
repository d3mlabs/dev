# typed: false
# frozen_string_literal: true

require "test_helper"
require "pathname"
require "dev/lifecycle"
require "dev/cli/target_declaration_parser"
require "yaml"

transform!(RSpock::AST::Transformation)
class Dev::Cli::TargetDeclarationParserTest < Minitest::Test
  test "parse_all turns the targets: mapping into Targets in declaration order, ids through the enums" do
    Given "cellbound-3d's declared targets, as dev.yml spells them"
    raw = YAML.safe_load(<<~YAML)
      cellbound-3d:
        desc: Client
        platforms: [win64, linux64]
        configs: [dev, release]
      cellbound-3d-server:
        platforms: [linux64]
        configs: [dev, release]
      opencell:
        desc: Simulation library
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then
    targets.keys == ["cellbound-3d", "cellbound-3d-server", "opencell"]
    targets["cellbound-3d"] == Dev::Lifecycle::TargetDeclaration.new(
      name: "cellbound-3d",
      desc: "Client",
      platforms: [Dev::Lifecycle::Platform::Win64, Dev::Lifecycle::Platform::Linux64],
      configs: [Dev::Lifecycle::Config::Development, Dev::Lifecycle::Config::Release],
    )
    targets["cellbound-3d-server"].desc == "(no description)"
    targets["cellbound-3d-server"].platforms == [Dev::Lifecycle::Platform::Linux64]
    targets["opencell"] == Dev::Lifecycle::TargetDeclaration.new(name: "opencell", desc: "Simulation library")
  end

  test "parse_all with no targets: key declares none" do
    Expect
    Dev::Cli::TargetDeclarationParser.new.parse_all(nil) == {}
  end

  test "parse coerces a non-string desc the way CommandParser does: #{raw_desc.inspect}" do
    Expect
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { "desc" => raw_desc }).desc == desc

    Where
    raw_desc | desc
    nil      | "(no description)"
    ""       | "(no description)"
    true     | "true"
    42       | "42"
  end

  test "targets: must be a mapping" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse_all(["cellbound-3d"])

    Then
    raises Dev::Cli::TargetDeclarationParser::InvalidTargetsError
  end

  test "a target entry must be a mapping: #{entry.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse_all({ "opencell" => entry })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidTargetError)
    error.message.include?("target 'opencell'")

    Where
    entry
    nil
    "./bin/build"
    ["win64"]
  end

  test "an axis must be a list of ids: #{key}: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { key => raw })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidAxisError)
    error.message.include?("target 'opencell': '#{key}' must be a list of ids")

    Where
    key         | raw
    "platforms" | "win64"
    "platforms" | [1]
    "configs"   | { "dev" => true }
  end

  test "an id outside dev's closed set is refused naming the target and listing the set: #{key}: #{id}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { key => [id] })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidAxisError)
    error.message.include?("target 'opencell': #{key}:")
    error.message.include?(set)

    Where
    key         | id            | set
    "platforms" | "Win64"       | "win64, linux64, macos"
    "platforms" | "windows-x64" | "win64, linux64, macos"
    "configs"   | "Shipping"    | "debug, dev, release"
  end

  test "builder: and packager: each take a script as a string or a built-in by name; no packager: means archive (dev#692)" do
    Given "cellbound-3d's editor, client and snappy's steam targets, as dev.yml spells them"
    raw = YAML.safe_load(<<~YAML)
      cellbound-3d-editor:
        platforms: [linux64, macos]
        builder: ./bin/build-editor
        packager: none
      cellbound-3d:
        platforms: [win64, linux64]
        configs: [dev, release]
        builder: ./bin/build
      snappy-steam:
        platforms: [win64]
        builder: ./bin/build.sh
        packager: as-is
      combatmode:
        builder: ./bin/layout
        packager: ./bin/zip-addon
      rspock: {}
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then
    targets["cellbound-3d-editor"].builder == Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build-editor")
    targets["cellbound-3d-editor"].packager == Dev::Lifecycle::PackagerSpec::None.new
    !targets["cellbound-3d-editor"].packageable?
    targets["cellbound-3d"].builder == Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
    targets["cellbound-3d"].packager == Dev::Lifecycle::PackagerSpec::Archive.new
    targets["snappy-steam"].packager == Dev::Lifecycle::PackagerSpec::AsIs.new
    targets["combatmode"].packager == Dev::Lifecycle::PackagerSpec::Script.new(command: "./bin/zip-addon")
    targets["rspock"].builder.nil?
    targets["rspock"].packager == Dev::Lifecycle::PackagerSpec::Archive.new
  end

  test "run: takes a command line and no run: declares none: the target is runnable iff it has one (dev#754)" do
    Given
    raw = YAML.safe_load(<<~YAML)
      snappy-steam:
        platforms: [win64]
        builder: ./bin/build.sh
        run: ./bin/editor.sh -game
      rspock: {}
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then
    targets["snappy-steam"].launcher == Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/editor.sh -game")
    targets["snappy-steam"].runnable?
    targets["rspock"].launcher.nil?
    !targets["rspock"].runnable?
  end

  test "run: as a mapping is refused: dev has no built-in launcher to name" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("cellbound-3d", { "run" => { "unreal" => { "map" => "Lobby" } } })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidRunError)
    error.message.include?("target 'cellbound-3d': `run:` as a mapping names a built-in launcher, and dev has none")
    error.message.include?("`run: ./bin/editor.sh`")
  end

  test "packager: rubygem is the gem packager: `name:` the gem's name (default the target's), `root:` its directory (default `.`), `files:` its selection (default the whole root); as-is takes the kind it adopts (dev#434, dev#552, dev#941): #{raw.inspect}" do
    When
    declaration = Dev::Cli::TargetDeclarationParser.new.parse("rspock", { "packager" => YAML.safe_load(raw) })

    Then
    declaration.packager == spec

    Where
    raw                                                              | spec
    "rubygem"                                                        | Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock")
    "{ rubygem: {} }"                                                | Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock")
    "{ rubygem: { name: ast_transform } }"                           | Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "ast_transform")
    "{ rubygem: { root: gems/rspock } }"                             | Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock", root: "gems/rspock")
    "{ rubygem: { files: [lib, LICENSE, '!lib/scratch'] } }"         | Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock", files: Dev::Lifecycle::FileSelection.parse(["lib", "LICENSE", "!lib/scratch"]))
    "{ as-is: { kind: gem } }"                                       | Dev::Lifecycle::PackagerSpec::AsIs.new(kind: Dev::Lifecycle::ArtifactKind::Gem)
    "{ as-is: {} }"                                                  | Dev::Lifecycle::PackagerSpec::AsIs.new
  end

  test "rubygem's retired `gemspec:` and a malformed option are refused naming the vocabulary (dev#941): #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("rspock", { "packager" => YAML.safe_load(raw) })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidPackagerError)
    error.message.start_with?("target 'rspock': rubygem")
    error.message.include?(fragment)

    Where
    raw                                            | fragment
    "{ rubygem: { gemspec: lib/x.gemspec } }"      | "`gemspec:` is retired: the gemspec is `<root>/<name>.gemspec`; declare `name:` and `root:`"
    "{ rubygem: { name: '' } }"                    | "`name:` is a gem name"
    "{ rubygem: { name: [x] } }"                   | "`name:` is a gem name"
    "{ rubygem: { root: /abs } }"                  | "`root:` is a directory inside the project"
    "{ rubygem: { root: ../up } }"                 | "`root:` is a directory inside the project"
    "{ rubygem: { files: lib } }"                  | "`files:` is a list of patterns"
    "{ rubygem: { files: [''] } }"                 | "`files:`"
    "{ rubygem: { vendor: true } }"                | "takes files, name, root, not vendor"
  end

  test "a packager: string that is not a built-in's name is a script: #{raw.inspect}" do
    Expect
    Dev::Cli::TargetDeclarationParser.new.parse("combatmode", { "packager" => raw }).packager ==
      Dev::Lifecycle::PackagerSpec::Script.new(command: raw)

    Where
    raw
    "./bin/zip-addon"
    "make package"
    "nuget"
  end

  test "build: and package: are no longer target keys: the parser reads only builder: and packager: (the loader refuses the retired spellings)" do
    Given "a target spelling its ports the current way beside a stray retired key the loader would have refused"
    raw = YAML.safe_load(<<~YAML)
      snappy-steam:
        builder: ./bin/build.sh
        packager: as-is
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then
    targets["snappy-steam"].builder == Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build.sh")
    targets["snappy-steam"].packager == Dev::Lifecycle::PackagerSpec::AsIs.new
    !Dev::Cli::TargetDeclarationParser.const_defined?(:DEPRECATED_PORT_KEYS)
    !Dev::Cli::TargetDeclarationParser.const_defined?(:ConflictingPortError)
  end

  test "packager: archive takes its form and vendoring as options: #{options.inspect}" do
    Given
    raw = YAML.safe_load(options)

    Expect
    Dev::Cli::TargetDeclarationParser.new.parse("ue-toolchain", { "packager" => raw }).packager ==
      Dev::Lifecycle::PackagerSpec::Archive.new(form: form, vendor: vendor)

    Where
    options                                   | form                                                                                  | vendor
    "archive"                                 | Dev::Lifecycle::Archive::Form::Zip.new                                                | false
    "{ archive: {} }"                         | Dev::Lifecycle::Archive::Form::Zip.new                                                | false
    "{ archive: { format: zip } }"            | Dev::Lifecycle::Archive::Form::Zip.new                                                | false
    "{ archive: { format: tar } }"            | Dev::Lifecycle::Archive::Form::Tar.new                                                | false
    "{ archive: { split: 2GiB } }"            | Dev::Lifecycle::Archive::Form::Tar.new(split: Dev::Lifecycle::ByteSize.parse("2GiB")) | false
    "{ archive: { format: tar, split: 2GiB } }" | Dev::Lifecycle::Archive::Form::Tar.new(split: Dev::Lifecycle::ByteSize.parse("2GiB")) | false
    "{ archive: { vendor: true } }"           | Dev::Lifecycle::Archive::Form::Zip.new                                                | true
    "{ archive: { vendor: false } }"          | Dev::Lifecycle::Archive::Form::Zip.new                                                | false
    "{ archive: { format: tar, vendor: true } }" | Dev::Lifecycle::Archive::Form::Tar.new                                             | true
  end

  test "packager: archive takes files: as a list of gitignore-syntax patterns, in order, beside its other options (dev#675)" do
    Given "dev's own two targets, as dev.yml spells them, and a tar form carrying a selection"
    raw = YAML.safe_load(<<~YAML)
      dev-core:
        packager:
          archive:
            files:
              - bin
              - lib
              - "!lib/scratch"
              - VERSION
      dev:
        packager: { archive: { files: [deploy/d3mlabs/config.yml, deploy/d3mlabs/Brewfile] } }
      ai-flow:
        packager: { archive: { format: tar, files: [exe, lib], vendor: true } }
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then
    targets["dev-core"].packager ==
      Dev::Lifecycle::PackagerSpec::Archive.new(files: Dev::Lifecycle::FileSelection.parse(["bin", "lib", "!lib/scratch", "VERSION"]))
    targets["dev"].packager ==
      Dev::Lifecycle::PackagerSpec::Archive.new(files: Dev::Lifecycle::FileSelection.parse(["deploy/d3mlabs/config.yml", "deploy/d3mlabs/Brewfile"]))
    targets["ai-flow"].packager == Dev::Lifecycle::PackagerSpec::Archive.new(
      form: Dev::Lifecycle::Archive::Form::Tar.new, files: Dev::Lifecycle::FileSelection.parse(["exe", "lib"]), vendor: true,
    )
    targets["dev-core"].packager.to_s == "archive, files: bin lib !lib/scratch VERSION"
  end

  test "a port's script form must be a command line: #{key}: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { key => raw })

    Then
    error = raises(error_class)
    error.message.include?("target 'opencell': `#{key}:` must be a command line")

    Where
    key        | raw     | error_class
    "builder"  | ""      | Dev::Cli::TargetDeclarationParser::InvalidBuilderError
    "builder"  | "   "   | Dev::Cli::TargetDeclarationParser::InvalidBuilderError
    "run"      | ""      | Dev::Cli::TargetDeclarationParser::InvalidRunError
    "run"      | "  "    | Dev::Cli::TargetDeclarationParser::InvalidRunError
    "run"      | true    | Dev::Cli::TargetDeclarationParser::InvalidRunError
    "run"      | ["sh"]  | Dev::Cli::TargetDeclarationParser::InvalidRunError
    "run"      | nil     | Dev::Cli::TargetDeclarationParser::InvalidRunError
    "packager" | "   "   | Dev::Cli::TargetDeclarationParser::InvalidPackagerError
    "packager" | ""      | Dev::Cli::TargetDeclarationParser::InvalidPackagerError
  end

  test "builder: fleet names dev's fleet builder, bare or with its pools file (dev#1082): #{raw}" do
    When
    declaration = Dev::Cli::TargetDeclarationParser.new.parse("fleet", { "builder" => YAML.safe_load(raw) })

    Then
    declaration.builder == Dev::Lifecycle::BuilderSpec::Fleet.new(pools: Pathname.new(pools))
    declaration.builder.to_s == rendered

    Where
    raw                                      | pools             | rendered
    "fleet"                                  | "pools.yml"       | "fleet"
    "{ fleet: {} }"                          | "pools.yml"       | "fleet"
    "{ fleet: { pools: fleet/pools.yml } }"  | "fleet/pools.yml" | "fleet (pools: fleet/pools.yml)"
  end

  test "a builder: that is neither a command line, a built-in nor a mapping is refused: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { "builder" => raw })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidBuilderError)
    error.message.include?("target 'opencell': `builder:` is a script's command line, a built-in's name (fleet)")
    error.message.include?("got #{raw.inspect}")

    Where
    raw
    nil
    ["sh"]
    42
    true
  end

  test "a builder: mapping naming no built-in, or carrying options it does not take, is refused: #{raw}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("cellbound-3d", { "builder" => YAML.safe_load(raw) })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidBuilderError)
    error.message.include?("target 'cellbound-3d'")
    error.message.include?(message)

    Where
    raw                                   | message
    "{ unreal: { engine: 5.6 } }"         | "unknown builder \"unreal\" (built-ins: fleet)"
    "{ fleet: {}, unreal: {} }"           | "one built-in's name to its options (`{ fleet: { pools: pools.yml } }`)"
    "{ fleet: pools.yml }"                | "one built-in's name to its options"
    "{ fleet: { file: pools.yml } }"      | "fleet takes pools, not file"
    "{ fleet: { pools: /etc/pools.yml } }" | "fleet: `pools:` is a file inside the project, relative to its root (`fleet/pools.yml`), got \"/etc/pools.yml\""
    "{ fleet: { pools: ../pools.yml } }"  | "fleet: `pools:` is a file inside the project"
    "{ fleet: { pools: 3 } }"             | "fleet: `pools:` is a file inside the project"
  end

  test "a packager: that is neither a command line, a built-in nor a mapping is refused: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { "packager" => raw })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidPackagerError)
    error.message.include?("target 'opencell': `packager:` is a script's command line, a built-in's name (archive, as-is, none, rubygem)")
    error.message.include?("got #{raw.inspect}")

    Where
    raw
    nil
    ["archive"]
    42
    true
  end

  test "a packager: mapping naming no built-in, or carrying options it does not take, is refused: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { "packager" => YAML.safe_load(raw) })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidPackagerError)
    error.message.include?("target 'opencell'")
    error.message.include?(message)

    Where
    raw                                        | message
    "{ nuget: {} }"                            | "unknown packager \"nuget\" (built-ins: archive, as-is, none, rubygem)"
    "{ as-is: { kind: tarball } }"             | "as-is: unknown artifact kind \"tarball\" (archive, gem, image)"
    "{ rubygem: { name: 3 } }"                 | "rubygem: `name:` is a gem name (letters, digits, `_`, `-`, `.`), got 3"
    "{ rubygem: { sign: true } }"              | "rubygem takes files, name, root, not sign"
    "{ archive: {}, as-is: {} }"               | "one built-in's name to its options"
    "{ archive: tar }"                         | "one built-in's name to its options"
    "{ as-is: { strip: true } }"               | "as-is takes kind, not strip"
    "{ none: { why: not } }"                   | "none takes no options, got why"
    "{ archive: { level: 9 } }"                | "archive takes format, split, vendor, files, not level"
    "{ archive: { format: 7z } }"              | "archive: unknown archive format \"7z\""
    "{ archive: { split: 2GB } }"              | "archive: \"2GB\" is not a size"
    "{ archive: { format: zip, split: 2GiB } }" | "archive: `split:` needs the tar format"
    "{ archive: { vendor: yes please } }"      | "archive: `vendor:` is true or false, got \"yes please\""
    "{ archive: { vendor: 1 } }"               | "archive: `vendor:` is true or false, got 1"
    "{ archive: { files: bin } }"              | "archive: `files:` is a list of patterns (`[bin, lib, VERSION]`), got \"bin\""
    "{ archive: { files: [] } }"               | "archive: `files:` is a list of patterns (`[bin, lib, VERSION]`), got []"
    "{ archive: { files: [bin, 1] } }"         | "archive: `files:` is a list of patterns (`[bin, lib, VERSION]`), got [\"bin\", 1]"
    "{ archive: { files: [bin, \"!\"] } }"     | "archive: `files:` \"!\" is not a pattern: nothing to match"
  end

  test "the rules a target owns surface from its constructor: #{name} #{entry.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse(name, entry)

    Then
    raises error_class

    Where
    name                 | entry                                                                              | error_class
    "cellbound-3d-win64" | {}                                                                                 | Dev::Lifecycle::TargetDeclaration::ReservedTargetSuffixError
    "Cellbound"          | {}                                                                                 | Dev::Lifecycle::TargetDeclaration::InvalidTargetNameError
    "opencell"           | { "configs" => ["release", "release"] }                                            | Dev::Lifecycle::TargetDeclaration::DuplicateAxisValueError
    "opencell"           | { "platforms" => { "win64" => {} }, "deps" => ["build"] }                          | Dev::Lifecycle::TargetDeclaration::EdgeBesidePlatformsMapError
  end

  test "deps:, exports: and depends_on: are read as declared — group names as symbols, target names as spelled (dev#795)" do
    Given "snappy's declarations, as the plan spells them"
    raw = YAML.safe_load(<<~YAML)
      snappy-editor:
        platforms: [linux64, macos]
        builder: ./bin/build.sh
        exports: [project, runtime]
      snappy-tests:
        run: ./bin/test.sh
        deps: [test]
        depends_on: [snappy-editor-linux64]
      snappy-format:
        run: ./bin/format.sh
        deps: []
      snappy-tool:
        carries: [snappy-tool-integration]
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then "an absent deps: leaves the declaration its shape's default; a declared one, empty included, is the list; the flat form is every platform's"
    targets["snappy-editor"].edges_for(Dev::Lifecycle::Platform::Linux64) ==
      Dev::Lifecycle::TargetEdges.new(deps: [:build, :project], exports: [:project, :runtime])
    targets["snappy-editor"].edges_for(Dev::Lifecycle::Platform::Macos) == targets["snappy-editor"].edges_for(Dev::Lifecycle::Platform::Linux64)
    targets["snappy-tests"].edges_for(nil) ==
      Dev::Lifecycle::TargetEdges.new(deps: [:test], exports: [:project], depends_on: ["snappy-editor-linux64"])
    targets["snappy-format"].edges_for(nil).deps == []
    targets["snappy-tool"].edges_for(nil).carries == ["snappy-tool-integration"]
    targets["snappy-format"].edges_for(nil).carries == []
  end

  test "platforms: as a map holds each platform's edges in its block — the five keys, each defaulting as the flat form's would (dev#877)" do
    Given "the plan's app-tests, and an editor whose exports differ per platform beside a block left to the defaults"
    raw = YAML.safe_load(<<~YAML)
      app-tests:
        builder: ./bin/build-tests.sh
        run: ./bin/test.sh
        platforms:
          win64:
            environment: app-win
            deps: [build, project, test, sdk_win]
            depends_on: [app-win64]
          linux64:
            environment: app-linux
            deps: [build, project, test, sdk_linux]
            depends_on: [app-linux64]
      cellbound-3d-editor:
        builder: ./bin/build-editor
        platforms:
          macos: { environment: host, deps: [editor, project], exports: [project, editor] }
          linux64: {}
      mod-base-lint:
        run: ./bin/lint.sh
        platforms:
          linux64: { deps: [shell], carries: [lint-integration] }
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then "the platforms are the map's keys, in order, and each block is its platform's edges"
    targets["mod-base-lint"].edges_for(Dev::Lifecycle::Platform::Linux64).carries == ["lint-integration"]
    targets["app-tests"].platforms == [Dev::Lifecycle::Platform::Win64, Dev::Lifecycle::Platform::Linux64]
    targets["app-tests"].edges_for(Dev::Lifecycle::Platform::Win64) == Dev::Lifecycle::TargetEdges.new(
      environment: Dev::EnvironmentRef::Image.new(name: "app-win"),
      deps: [:build, :project, :test, :sdk_win],
      exports: [:project],
      depends_on: ["app-win64"],
    )
    targets["app-tests"].edges_for(Dev::Lifecycle::Platform::Linux64) == Dev::Lifecycle::TargetEdges.new(
      environment: Dev::EnvironmentRef::Image.new(name: "app-linux"),
      deps: [:build, :project, :test, :sdk_linux],
      exports: [:project],
      depends_on: ["app-linux64"],
    )
    targets["app-tests"].builder == Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build-tests.sh")
    targets["app-tests"].runnable?
    targets["cellbound-3d-editor"].edges_for(Dev::Lifecycle::Platform::Macos) == Dev::Lifecycle::TargetEdges.new(
      environment: Dev::EnvironmentRef::Host.new, deps: [:editor, :project], exports: [:project, :editor],
    )
    targets["cellbound-3d-editor"].edges_for(Dev::Lifecycle::Platform::Linux64) ==
      Dev::Lifecycle::TargetEdges.new(deps: [:build, :project], exports: [:project])
    targets["mod-base-lint"].edges_for(Dev::Lifecycle::Platform::Linux64) ==
      Dev::Lifecycle::TargetEdges.new(deps: [:shell], exports: [:project], carries: ["lint-integration"])
  end

  test "an edge key beside a platforms: map is refused naming the move: #{key}" do
    Given
    raw = YAML.safe_load(<<~YAML)
      platforms:
        win64: { environment: app-win }
        linux64: { environment: app-linux }
      #{key}: #{value}
    YAML

    When
    Dev::Cli::TargetDeclarationParser.new.parse("app-tests", raw)

    Then
    error = raises(Dev::Lifecycle::TargetDeclaration::EdgeBesidePlatformsMapError)
    error.message.include?("target 'app-tests': `#{key}:` beside a `platforms:` map")
    error.message.include?("lives inside each platform's block; move it there")

    Where
    key           | value
    "environment" | "app-linux"
    "deps"        | "[build, project]"
    "exports"     | "[project]"
    "depends_on"  | "[app-win64]"
  end

  test "a platforms: block must be a mapping of the five edge keys: #{fault}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("app-tests", { "platforms" => YAML.safe_load(platforms) })

    Then
    error = raises(error_class)
    error.message.include?("target 'app-tests'")
    error.message.include?(says)

    Where
    fault                            | platforms                                | error_class                                                  | says
    "a bare value"                   | "{ win64: app-win }"                     | Dev::Cli::TargetDeclarationParser::InvalidPlatformBlockError | "`platforms: win64:` is a mapping of the platform's edges"
    "a null block"                   | "{ win64: ~ }"                           | Dev::Cli::TargetDeclarationParser::InvalidPlatformBlockError | "`{}` for the defaults), got nil"
    "a port in a block"              | "{ win64: { builder: ./bin/build.sh } }" | Dev::Cli::TargetDeclarationParser::InvalidPlatformBlockError | "`platforms: win64:` takes environment, deps, exports, depends_on, carries, not builder"
    "configs in a block"             | "{ win64: { configs: [dev] } }"          | Dev::Cli::TargetDeclarationParser::InvalidPlatformBlockError | "never one platform's"
    "a key outside the id set"       | "{ Win64: {} }"                          | Dev::Cli::TargetDeclarationParser::InvalidAxisError          | "platforms: unknown platform \"Win64\""
    "a malformed deps inside"        | "{ win64: { deps: build } }"             | Dev::Cli::TargetDeclarationParser::InvalidGroupsError        | "`platforms: win64:` `deps:` is a list of group names"
    "a malformed depends_on inside"  | "{ win64: { depends_on: app } }"         | Dev::Cli::TargetDeclarationParser::InvalidDependsOnError     | "`platforms: win64:` `depends_on:` is a list of target names"
    "a malformed environment inside" | "{ win64: { environment: [app-win] } }"  | Dev::Cli::TargetDeclarationParser::InvalidEnvironmentError   | "`platforms: win64:` 'environment' must name an image block"
  end

  test "deps: and exports: must be a list of group names: #{key}: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { key => raw })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidGroupsError)
    error.message.include?("target 'opencell': `#{key}:` is a list of group names from dependencies.rb (`[build, project]`), got #{raw.inspect}")

    Where
    key       | raw
    "deps"    | nil
    "deps"    | "build"
    "deps"    | [1]
    "deps"    | [""]
    "exports" | { "project" => true }
    "exports" | ["project", nil]
  end

  test "#{key}: must be a list of target names: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { key => raw })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidDependsOnError)
    error.message.include?("target 'opencell': `#{key}:` is a list of target names (`[snappy-editor-linux64]`), got #{raw.inspect}")

    Where
    key          | raw
    "depends_on" | nil
    "depends_on" | "snappy-editor"
    "depends_on" | [1]
    "depends_on" | [""]
    "depends_on" | { "snappy-editor" => "linux64" }
    "carries"    | "xcode-integration"
    "carries"    | [1]
  end

  test "an edge list naming a value twice surfaces from the declaration's constructor: #{key}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { key => [value, value] })

    Then
    raises Dev::Lifecycle::TargetDeclaration::DuplicateEdgeError

    Where
    key          | value
    "deps"       | "shell"
    "exports"    | "project"
    "depends_on" | "snappy-editor"
  end

  test "environment: as one name is a single reference for every build — an image's, or host" do
    Given
    raw = YAML.safe_load(<<~YAML)
      cellbound-3d:
        platforms: [win64, linux64]
        configs: [dev, release]
        environment: cellbound-3d-linux
      opencell:
        environment: host
    YAML

    When
    targets = Dev::Cli::TargetDeclarationParser.new.parse_all(raw)

    Then
    targets["cellbound-3d"].environment_for(Dev::Lifecycle::Platform::Win64) == Dev::EnvironmentRef::Image.new(name: "cellbound-3d-linux")
    targets["cellbound-3d"].environment_for(Dev::Lifecycle::Platform::Linux64) == Dev::EnvironmentRef::Image.new(name: "cellbound-3d-linux")
    targets["opencell"].environment_for(nil) == Dev::EnvironmentRef::Host.new
  end

  test "environment: omitted leaves the target to the project's default" do
    Expect
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", {}).environment_for(nil).nil?
  end

  test "environment: must be a name — a mapping of platform id to name included: #{raw.inspect}" do
    When
    Dev::Cli::TargetDeclarationParser.new.parse("opencell", { "platforms" => ["win64"], "environment" => raw })

    Then
    error = raises(Dev::Cli::TargetDeclarationParser::InvalidEnvironmentError)
    error.message.include?("target 'opencell': 'environment' must name an image block or be 'host'")
    error.message.include?(says)

    Where
    raw                        | says
    nil                        | "got nil"
    ""                         | 'got ""'
    42                         | "got 42"
    ["cellbound-3d-linux"]     | "got [\"cellbound-3d-linux\"]"
    { "win64" => "cb-linux" }  | 'got {"win64" => "cb-linux"}'
  end
end

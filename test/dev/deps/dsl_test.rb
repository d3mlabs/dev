# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DSLTest < Minitest::Test
  Requirement = Dev::Deps::Requirement

  test "cmake url: routes to the :url integration — the URL is the whole address" do
    When "defining a url-backed cmake dep"
    config = Dev::Deps.define do
      group :project do
        cmake "boost",
          url: "https://example.com/boost.tar.gz",
          tag: "boost-1.90.0"
      end
    end

    Then "the url is the source; the tag is a display label, never a requirement"
    decls = config.declarations
    decls.size == 1
    decls[0].name == "boost"
    decls[0].integration == :url
    decls[0].scope.group == :project
    decls[0].coordinate == Dev::Deps::Url.new(url: "https://example.com/boost.tar.gz")
    decls[0].requirement.any?
    decls[0].options == {}
    decls[0].materialization["version_label"] == "boost-1.90.0"
  end

  test "github: shorthand expands org/repo to full URL" do
    When "defining with github: shorthand"
    config = Dev::Deps.define do
      group :project do
        cmake "cereal", github: "USCiLab/cereal", tag: "v1.3.2"
      end
    end

    Then "the expanded URL lands as the source, not an option; the tag is the requirement"
    decl = config.declarations[0]
    decl.coordinate == Dev::Deps::GitRemote.new(url: "https://github.com/USCiLab/cereal")
    decl.options == {}
    decl.requirement == Requirement::Exact.new(version: "v1.3.2")
  end

  test "github: shorthand with org only appends dep name" do
    When "defining with org-only github: shorthand"
    config = Dev::Deps.define do
      group :project do
        cmake "axmol", github: "axmolengine", tag: "v2.11.2"
      end
    end

    Then
    config.declarations[0].coordinate == Dev::Deps::GitRemote.new(url: "https://github.com/axmolengine/axmol")
  end

  test "luarocks() produces ScopedDeclaration with luarocks integration" do
    When "defining a luarocks dep"
    config = Dev::Deps.define do
      group :test do
        luarocks "luaunit", ">= 3.5"
      end
    end

    Then
    decl = config.declarations[0]
    decl.name == "luaunit"
    decl.integration == :luarocks
    decl.scope.group == :test
    decl.requirement == Requirement.parse(">= 3.5")
  end

  test "custom() produces ScopedDeclaration with arbitrary integration" do
    When "defining a custom integration dep"
    config = Dev::Deps.define do
      group :project do
        custom "CombatMode", ">= 1.0", integration: :wow_curseforge, release_type: "stable"
      end
    end

    Then "the requirement is the positional; the rest is the integration's options"
    decl = config.declarations[0]
    decl.name == "CombatMode"
    decl.integration == :wow_curseforge
    decl.requirement == Requirement.parse(">= 1.0")
    decl.options == { "release_type" => "stable" }
  end

  test "lua_version() stores the lua version" do
    When "defining a lua version"
    config = Dev::Deps.define do
      lua_version "5.1"
    end

    Then
    config.lua_version == "5.1"
  end

  test "register creates integration and DSL method in one call" do
    When "registering and using a custom integration"
    config = Dev::Deps.define do
      register :wow_curseforge, "WoWCurseforgeIntegration"

      group :project do
        wow_curseforge "CombatMode", ">= 1.0"
      end
    end

    Then
    decl = config.declarations[0]
    decl.name == "CombatMode"
    decl.integration == :wow_curseforge
    decl.requirement == Requirement.parse(">= 1.0")
    config.registered_integrations[:wow_curseforge] == "WoWCurseforgeIntegration"
  end

  test "ficsit() version: is the requirement under the keyword SMR writes it as" do
    When "defining a ficsit mod dep the way SMR writes the range"
    config = Dev::Deps.define do
      group :project do
        ficsit "SML", version: "^3.12.0"
      end
    end

    Then
    decl = config.declarations[0]
    decl.name == "SML"
    decl.integration == :ficsit
    decl.scope.group == :project
    decl.requirement == Requirement.parse("^3.12.0")
  end

  test "ficsit() takes the positional in dev's language" do
    When
    config = Dev::Deps.define do
      group :project do
        ficsit "SML", "^3.12"
      end
    end

    Then
    config.declarations[0].requirement == Requirement.parse("^3.12")
  end

  test "ficsit() refuses the requirement said twice" do
    When "giving both the positional and version:"
    Dev::Deps.define do
      group :project do
        ficsit "SML", "^3.12", version: "^3.12.0"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::TwoRequirementsError
  end

  test "ficsit() without a requirement asks Any" do
    When "defining a ficsit dep without version"
    config = Dev::Deps.define do
      group :project do
        ficsit "AreaActions"
      end
    end

    Then
    decl = config.declarations[0]
    decl.name == "AreaActions"
    decl.integration == :ficsit
    decl.requirement.any?
    decl.options == {}
  end

  test "ficsit() reads the retired target: #{spelling} as targets: [#{expected}], with a deprecated: line naming it (dev#840)" do
    When "defining a ficsit dep with the retired keyword"
    config = Dev::Deps.define do
      group :project do
        ficsit "MyMod", version: "^1.0", target: spelling
      end
    end

    Then "the row narrows to that target in dev's grammar, and the keyword reaches neither the options nor the materialization"
    decl = config.declarations[0]
    decl.requirement == Requirement.parse("^1.0")
    decl.targets.map(&:name) == [expected]
    decl.materialization == {}
    !decl.options.key?("target")
    config.deprecations == [
      "deprecated: target: #{spelling.inspect} is retired — ficsit \"MyMod\" reads it as targets: [#{expected.inspect}]; say that on the row",
    ]

    Where
    spelling        | expected
    "Windows"       | "MyMod-win64"
    "WindowsServer" | "MyMod-server-win64"
    "LinuxServer"   | "MyMod-server-linux64"
  end

  test "ficsit() joins the retired target: to the row's targets:, once" do
    When "a row saying both, overlapping"
    config = Dev::Deps.define do
      ficsit "SML", version: "^3.12.0", targets: ["SML-win64", "SML-server-linux64"], target: "LinuxServer"
    end

    Then
    config.declarations[0].targets.map(&:name) == ["SML-win64", "SML-server-linux64"]
  end

  test "ficsit() refuses a retired target: outside ficsit.app's spellings, naming them and targets:" do
    When
    Dev::Deps.define do
      ficsit "SML", version: "^3.12.0", target: "linux64"
    end

    Then
    e = raises Dev::Deps::GroupDSL::UnknownPlatformSpellingError
    e.message == "ficsit \"SML\": target: \"linux64\" is not one of ficsit.app's targets (Windows, WindowsServer, LinuxServer), " \
      "the only spellings the retired knob took — say what the row locks as targets: (SML-server-linux64)"
  end

  test "ficsit() without target: materializes nothing — every published target is locked (dev#838)" do
    When "defining a ficsit dep with no target"
    config = Dev::Deps.define do
      group :project do
        ficsit "SML", version: "^3.12.0"
      end
    end

    Then
    config.declarations[0].materialization == {}
    config.deprecations == []
  end

  test "a row's targets: narrows the pin to the named published targets, parsed in dev's grammar (dev#838)" do
    When "naming two of the mod's targets"
    config = Dev::Deps.define do
      ficsit "SML", version: "^3.12.0", targets: ["SML-server-linux64", "SML-win64"]
    end

    Then "the row carries them typed, in the order written, and they are not options"
    decl = config.declarations[0]
    decl.targets == [
      Dev::Deps::DependencyTarget.parse("SML-server-linux64", dependency: "SML"),
      Dev::Deps::DependencyTarget.parse("SML-win64", dependency: "SML"),
    ]
    decl.targets.map(&:name) == ["SML-server-linux64", "SML-win64"]
    !decl.options.key?("targets")
  end

  test "a row without targets: narrows nothing — every published target is locked (dev#838)" do
    When "declaring a mod bare"
    config = Dev::Deps.define do
      ficsit "SML", version: "^3.12.0"
    end

    Then
    config.declarations[0].targets == []
  end

  test "targets: takes a lone name as a one-element list" do
    When
    config = Dev::Deps.define do
      ficsit "SML", version: "^3.12.0", targets: "SML-server-linux64"
    end

    Then
    config.declarations[0].targets.map(&:name) == ["SML-server-linux64"]
  end

  test "targets: naming a target that is not the row's is refused, naming the grammar" do
    When "naming another dependency's target"
    Dev::Deps.define do
      ficsit "SML", version: "^3.12.0", targets: ["AreaActions-win64"]
    end

    Then
    e = raises Dev::Deps::GroupDSL::TargetNotOfDependencyError
    e.message == "ficsit \"SML\": targets: names \"AreaActions-win64\", which is not a target of SML — " \
      "a target of SML is SML, or SML-<role>[-<platform>] (SML-server-linux64)"
  end

  test "steam() locks its one depot under a target name: the row's targets:, or the dedicated server's default platform (dev#838)" do
    When "declaring a depot #{description}"
    config = Dev::Deps.define do
      steam "SatisfactoryServer", app: 1690800, targets: targets
    end

    Then "the pin's targets block names the one depot, with no facts: Steam publishes no hash"
    decl = config.declarations[0]
    decl.materialization == { "targets" => { expected => {} } }
    decl.targets == []

    Where
    description                 | targets                          | expected
    "bare"                      | nil                              | "SatisfactoryServer-linux64"
    "narrowed to the client OS" | ["SatisfactoryServer-win64"]     | "SatisfactoryServer-win64"
    "narrowed as a lone name"   | "SatisfactoryServer-macos"       | "SatisfactoryServer-macos"
  end

  test "steam() refuses targets: naming several depots — a steam pin is one depot in one tree" do
    When
    Dev::Deps.define do
      steam "SatisfactoryServer", app: 1690800, targets: ["SatisfactoryServer-linux64", "SatisfactoryServer-win64"]
    end

    Then
    e = raises Dev::Deps::GroupDSL::SeveralDepotTargetsError
    e.message == "steam \"SatisfactoryServer\": targets: names SatisfactoryServer-linux64, SatisfactoryServer-win64 — " \
      "a steam pin is one depot, so name one target"
  end

  test "steam() under a group's retired platform: #{spelling} locks the depot under #{expected}, with a deprecated: line (dev#840)" do
    When "declaring a depot in a group that still says platform:"
    config = Dev::Deps.define do
      group :integration, platform: spelling do
        steam "SatisfactoryServer", app: 1690800
      end
    end

    Then "the pin's targets block names the dependency on that spelling's platform; nothing rides as `platform` any more"
    config.declarations[0].materialization == { "targets" => { expected => {} } }
    config.deprecations == [
      "deprecated: group :integration's platform: #{spelling.inspect} is retired — steam \"SatisfactoryServer\" reads it as " \
        "targets: [#{expected.inspect}]; say that on the row",
    ]

    Where
    spelling        | expected
    "LinuxServer"   | "SatisfactoryServer-linux64"
    "WindowsServer" | "SatisfactoryServer-win64"
    "Windows"       | "SatisfactoryServer-win64"
  end

  test "steam() under a group platform: that its own targets: already names locks that one depot" do
    When
    config = Dev::Deps.define do
      group :integration, platform: "LinuxServer" do
        steam "SatisfactoryServer", app: 1690800, targets: ["SatisfactoryServer-linux64"]
      end
    end

    Then
    config.declarations[0].materialization == { "targets" => { "SatisfactoryServer-linux64" => {} } }
  end

  test "a group's retired platform: is read as the targets: of each ficsit row under it, with a deprecated: line each (dev#840)" do
    When "defining a group pinned to a platform, with two mods under it"
    config = Dev::Deps.define do
      group :integration, platform: "LinuxServer" do
        ficsit "SML", version: "^3.12.0"
        ficsit "AreaActions"
      end
    end

    Then "each row narrows to its own server target"
    sml, area = config.declarations
    sml.scope.group == :integration
    sml.targets.map(&:name) == ["SML-server-linux64"]
    area.targets.map(&:name) == ["AreaActions-server-linux64"]
    config.deprecations == [
      "deprecated: group :integration's platform: \"LinuxServer\" is retired — ficsit \"SML\" reads it as " \
        "targets: [\"SML-server-linux64\"]; say that on the row",
      "deprecated: group :integration's platform: \"LinuxServer\" is retired — ficsit \"AreaActions\" reads it as " \
        "targets: [\"AreaActions-server-linux64\"]; say that on the row",
    ]
  end

  test "a group's retired platform: and a row's retired target: are both read, each with its line" do
    When "a ficsit row under a LinuxServer group that also says target: Windows"
    config = Dev::Deps.define do
      group :integration, platform: "LinuxServer" do
        ficsit "SML", version: "^3.12.0", target: "Windows"
      end
    end

    Then "the row narrows to both, the group's first"
    config.declarations[0].targets.map(&:name) == ["SML-server-linux64", "SML-win64"]
    config.deprecations.size == 2
    config.deprecations[0].start_with?("deprecated: group :integration's platform: \"LinuxServer\"")
    config.deprecations[1].start_with?("deprecated: target: \"Windows\"")
  end

  test "a group's retired platform: that no row under it reads gets one line saying so" do
    When "a platform: on a group of gems and formulae, which never read it"
    config = Dev::Deps.define do
      group :tools, platform: "LinuxServer" do
        gem "rake"
        brew "jq"
      end
    end

    Then "the declarations are untouched and the knob is named as doing nothing"
    config.declarations.map(&:targets) == [[], []]
    config.deprecations == ["deprecated: group :tools's platform: \"LinuxServer\" is retired, and no row under the group reads it — drop it"]
  end

  test "a group's retired platform: outside ficsit.app's spellings is refused where a row reads it" do
    When
    Dev::Deps.define do
      group :integration, platform: "linux" do
        steam "SatisfactoryServer", app: 1690800
      end
    end

    Then
    e = raises Dev::Deps::GroupDSL::UnknownPlatformSpellingError
    e.message == "steam \"SatisfactoryServer\": group :integration's platform: \"linux\" is not one of ficsit.app's targets " \
      "(Windows, WindowsServer, LinuxServer), the only spellings the retired knob took — " \
      "say what the row locks as targets: (SatisfactoryServer-server-linux64)"
  end

  test "a manifest using no retired keyword has nothing deprecated to tell" do
    When
    config = Dev::Deps.define do
      group :integration do
        ficsit "SML", version: "^3.12.0", targets: ["SML-server-linux64"]
        steam "SatisfactoryServer", app: 1690800
      end
    end

    Then
    config.deprecations == []
  end

  test "the same dep declared in two groups produces two declarations, one per group" do
    When "declaring SML in :project (the root group) and :integration"
    config = Dev::Deps.define do
      group :project do
        ficsit "SML", version: "^3.12.0"
      end
      group :integration do
        ficsit "SML", version: "^3.12.0", targets: ["SML-server-linux64"]
      end
    end

    Then "both declarations exist, each with its own group and targets"
    sml = config.declarations.select { |d| d.name == "SML" }
    sml.size == 2
    sml.map { |d| d.targets.map(&:name) } == [[], ["SML-server-linux64"]]
    sml.map { |d| d.scope.group } == [:project, :integration]
  end

  test "group host: stamps the host onto every declaration in the group" do
    When "defining a darwin-gated group"
    config = Dev::Deps.define do
      group :editor, host: :darwin do
        gh "UnrealEngineMac",
          github: "d3mlabs/unreal-engine",
          tag: "5.8.0-mac-editor-1",
          assets: "UnrealEngine-Editor-Mac.tar.zst.*"
        xcode "26.1.1"
      end
    end

    Then "every member carries the group's host"
    config.declarations.size == 2
    config.declarations.all? { |d| d.scope.host == :darwin }
    config.declarations.all? { |d| d.options["host"].nil? }
  end

  test "per-declaration host: overrides the group and stays out of the options" do
    When "declaring a host-gated dep inside an ungated group"
    config = Dev::Deps.define do
      group :game do
        gh "UnrealEngine",
          github: "d3mlabs/unreal-engine",
          tag: "5.8.0-wine-7",
          assets: "UnrealEngine-Wine-Editor-Linux.tar.zst.*",
          host: :linux
      end
    end

    Then "the declaration carries the host as a first-class field only"
    decl = config.declarations[0]
    decl.scope.host == :linux
    decl.options["host"].nil?
  end

  test "xcode() declares a pinned xcode toolchain dep as a revision" do
    When "pinning the Xcode toolchain"
    config = Dev::Deps.define do
      group :build do
        xcode "26.1.1"
      end
    end

    Then "the declaration rides the :xcode integration; the exact version is an address"
    decl = config.declarations[0]
    decl.name == "xcode"
    decl.integration == :xcode
    decl.revision == "26.1.1"
    decl.requirement.any?
    decl.scope.group == :build
  end

  test "xcode() rejects a blank version — the exact version is the whole ask" do
    When "pinning nothing"
    Dev::Deps.define do
      group :build do
        xcode "  "
      end
    end

    Then
    raises ArgumentError
  end

  test "wwise() declares the SDK version as a revision and the companion package as materialization" do
    When "declaring the Wwise SDK with its UE integration"
    config = Dev::Deps.define do
      group :build do
        wwise "Wwise", sdk: "2023.1.14.8770", integration: "2023.1.14.3555", ue: "5.6"
      end
    end

    Then "the SDK version is the address; everything else is an install instruction"
    decl = config.declarations[0]
    decl.name == "Wwise"
    decl.integration == :wwise
    decl.revision == "2023.1.14.8770"
    decl.requirement.any?
    decl.materialization == {
      "integration_version" => "2023.1.14.3555",
      "ue" => "5.6",
      "packages" => ["SDK"],
      "deployment_platforms" => ["Windows_vc160", "Windows_vc170", "Linux", ""],
    }
    decl.scope.group == :build
  end

  test "wwise() carries explicit packages and deployment platforms untouched" do
    When "declaring a wider SDK selection"
    config = Dev::Deps.define do
      group :build do
        wwise "Wwise", sdk: "2023.1.14.8770", integration: "2023.1.14.3555", ue: "5.6",
          packages: ["SDK", "Authoring"], deployment_platforms: ["Linux", ""]
      end
    end

    Then
    decl = config.declarations[0]
    decl.materialization["packages"] == ["SDK", "Authoring"]
    decl.materialization["deployment_platforms"] == ["Linux", ""]
  end

  test "wwise() rejects a blank #{field} — both versions and the engine are the whole ask" do
    When "declaring with a blank #{field}"
    Dev::Deps.define do
      group :build do
        wwise "Wwise", **{ sdk: "2023.1.14.8770", integration: "2023.1.14.3555", ue: "5.6" }.merge(field => " ")
      end
    end

    Then
    raises ArgumentError

    Where
    field          | _
    :sdk           | nil
    :integration   | nil
    :ue            | nil
  end

  test "env block stamps env as a first-class field, not an option" do
    When "declaring a ci-scoped brew dep"
    config = Dev::Deps.define do
      group :build, host: :linux do
        env :ci do
          brew "ruby"
        end
      end
    end

    Then "env and the enclosing group's host both land as fields"
    decl = config.declarations[0]
    decl.scope.env == "ci"
    decl.scope.host == :linux
    decl.options["env"].nil?
  end

  test "gh() produces ScopedDeclaration named after the repo basename" do
    When "defining a gh release dep"
    config = Dev::Deps.define do
      group :build do
        gh "satisfactorymodding/UnrealEngine",
          tag: "5.6.1-css-83",
          assets: "UnrealEngine-CSS-Editor-Linux.tar.zst.*"
      end
    end

    Then "slug is source, tag is the exact requirement, the rest is materialization"
    decl = config.declarations[0]
    decl.name == "UnrealEngine"
    decl.integration == :gh
    decl.scope.group == :build
    decl.coordinate == Dev::Deps::RepoSlug.new(slug: "satisfactorymodding/UnrealEngine")
    decl.requirement == Requirement::Exact.new(version: "5.6.1-css-83")
    decl.options == {}
    decl.materialization["asset_pattern"] == "UnrealEngine-CSS-Editor-Linux.tar.zst.*"
    !decl.materialization.key?("install_dir")
  end

  test "gh() with neither assets: nor build: is the source tree: github: shorthand names the dep, the slug is the coordinate, nothing rides materialization" do
    When "defining a gh source-tree dep"
    config = Dev::Deps.define do
      group :game do
        gh "UnrealEngine", github: "EpicGames/UnrealEngine", tag: "5.6.1-release"
      end
    end

    Then "the row is the tree as-is, and the manifest spells nothing retired"
    decl = config.declarations[0]
    decl.name == "UnrealEngine"
    decl.integration == :gh
    decl.scope.group == :game
    decl.coordinate == Dev::Deps::RepoSlug.new(slug: "EpicGames/UnrealEngine")
    decl.requirement == Requirement::Exact.new(version: "5.6.1-release")
    decl.materialization == {}
    config.deprecations == []
  end

  test "gh() still reads a retired build: recipe as written, with a note naming the dev.yml builder: target that replaces it" do
    When "defining a gh dep with a build recipe"
    config = Dev::Deps.define do
      group :game do
        gh "UnrealEngine", github: "EpicGames/UnrealEngine", tag: "5.6.1-release", build: "bin/build-ue.sh"
      end
    end

    Then "the recipe rides the materialization for one release, and the manifest carries one note for the row"
    config.declarations[0].materialization == { "build" => "bin/build-ue.sh" }
    config.deprecations.size == 1
    config.deprecations[0] == 'deprecated: gh "UnrealEngine" builds its source with build: "bin/build-ue.sh" — ' \
      "the manifest says what, never how; move it to a dev.yml target with a `builder:` whose `deps:` names the row's group, " \
      "and drop build: (the row is then the source tree). A coming dev release refuses it."
  end

  test "gh() still reads build: :none as written, with a note saying the bare row already is the source tree" do
    When "defining a header-only gh dep the old way"
    config = Dev::Deps.define do
      group :project do
        gh "json", github: "nlohmann/json", tag: "v3.11.3", build: :none
      end
    end

    Then
    config.declarations[0].materialization["build"] == "none"
    config.deprecations == [
      'deprecated: gh "json" says build: :none — a gh row with neither assets: nor build: is the source tree; ' \
        "drop build:. A coming dev release refuses it.",
    ]
  end

  test "a manifest's deprecation notes are in declaration order across grouped and ungrouped rows" do
    When "spelling a retired keyword in a group, then at the top level"
    config = Dev::Deps.define do
      group :game do
        gh "UnrealEngine", github: "EpicGames/UnrealEngine", tag: "5.6.1-release", build: :none
      end
      gh "json", github: "nlohmann/json", tag: "v3.11.3", build: :none
    end

    Then
    config.deprecations.map { |note| note[/gh "(\w+)"/, 1] } == %w[UnrealEngine json]
  end

  test "gh() refuses assets: with build: — a row is the upstream's archives or its source, never both" do
    When "defining a gh dep with both"
    Dev::Deps.define do
      group :game do
        gh "UnrealEngine", github: "EpicGames/UnrealEngine", tag: "5.6.1-release",
          assets: "*.tar.zst.*", build: "bin/build-ue.sh"
      end
    end

    Then
    error = raises Dev::Deps::GroupDSL::AssetsWithBuildError
    error.message.include?("a row is one or the other")
  end

  test "gh sha: is an address — full SHA to the revision slot, requirement stays Any; the row is a source tree" do
    When "pinning a commit"
    config = Dev::Deps.define do
      group :project do
        gh "json", github: "nlohmann/json", sha: "9cca280a4d0ccf0c08f47a99aa71d1b0e52f8d03"
      end
    end

    Then "the slug is the source, the sha the revision, nothing rides materialization"
    decl = config.declarations[0]
    decl.integration == :gh
    decl.coordinate == Dev::Deps::RepoSlug.new(slug: "nlohmann/json")
    decl.revision == "9cca280a4d0ccf0c08f47a99aa71d1b0e52f8d03"
    decl.requirement.any?
    decl.materialization == {}
  end

  test "gh rejects a short sha — the same canonical-spelling rule as cmake commit:" do
    When "pinning an abbreviated SHA"
    Dev::Deps.define do
      group :project do
        gh "json", github: "nlohmann/json", sha: "9cca280"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::InvalidRevisionError
  end

  test "gh rejects assets: at a sha — a commit publishes no release to download from" do
    When "asking for release assets of a bare commit"
    Dev::Deps.define do
      group :project do
        gh "engine", github: "d3mlabs/unreal-engine",
          sha: "9cca280a4d0ccf0c08f47a99aa71d1b0e52f8d03", assets: "*.tar.zst.*"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::AssetsAtCommitError
  end

  test "gh() with {os}/{arch} in assets: carries the pattern and the upstream's spellings as install instruction" do
    When "declaring a per-platform prebuilt tool"
    config = Dev::Deps.define do
      group :project do
        gh "DepotDownloader", github: "SteamRE/DepotDownloader", tag: "DepotDownloader_3.4.0",
          assets: "DepotDownloader-{os}-{arch}.zip", os: { darwin: "macos" }, arch: { x86_64: "x64" }
      end
    end

    Then "the materialization is the pattern's lock shape; the declaration's options carry none of it"
    decl = config.declarations.first
    decl.coordinate == Dev::Deps::RepoSlug.new(slug: "SteamRE/DepotDownloader")
    decl.requirement == Requirement::Exact.new(version: "DepotDownloader_3.4.0")
    decl.options == {}
    decl.materialization == {
      "asset_pattern" => "DepotDownloader-{os}-{arch}.zip",
      "asset_os" => { "darwin" => "macos" },
      "asset_arch" => { "x86_64" => "x64" },
    }
    Dev::Deps::AssetPattern.from_lock(decl.materialization).expand(platform: "darwin-arm64") == "DepotDownloader-macos-arm64.zip"
  end

  test "gh() without placeholders in assets: is the materialization it always was — no spelling keys" do
    When
    config = Dev::Deps.define do
      group :build do
        gh "UnrealEngine", github: "d3mlabs/unreal-engine", tag: "5.8.0-wine-8",
          assets: "UnrealEngine-Wine-Editor-Linux.tar.zst.*"
      end
    end

    Then
    config.declarations.first.materialization == { "asset_pattern" => "UnrealEngine-Wine-Editor-Linux.tar.zst.*" }
  end

  test "gh rejects os:/arch: without assets: — a source tree selects no asset to spell" do
    When
    Dev::Deps.define do
      group :project do
        gh "json", github: "nlohmann/json", tag: "v3.11.3", os: { darwin: "macos" }
      end
    end

    Then
    raises Dev::Deps::GroupDSL::SpellingWithoutAssetsError
  end

  test "gh refuses a placeholder the host cannot fill, at definition" do
    When
    Dev::Deps.define do
      group :project do
        gh "tool", github: "o/tool", tag: "v1", assets: "tool-{platform}.zip"
      end
    end

    Then
    raises Dev::Deps::AssetPattern::UnknownPlaceholderError
  end

  test "gh refuses a spelling for a placeholder assets: does not use, at definition" do
    When
    Dev::Deps.define do
      group :project do
        gh "tool", github: "o/tool", tag: "v1", assets: "tool-{os}.zip", arch: { x86_64: "x64" }
      end
    end

    Then
    raises Dev::Deps::AssetPattern::AliasWithoutPlaceholderError
  end

  test "gh rejects tag: alongside sha: — an address forgoes the selection a requirement asks for" do
    When "stating both"
    Dev::Deps.define do
      group :project do
        gh "json", github: "nlohmann/json", tag: "v3.11.3",
          sha: "9cca280a4d0ccf0c08f47a99aa71d1b0e52f8d03"
      end
    end

    Then
    raises Dev::Deps::Declaration::RevisionWithRequirementError
  end

  test "gh takes a range over the repo's version tags as the positional" do
    When
    config = Dev::Deps.define do
      group :project do
        gh "json", "^3.11", github: "nlohmann/json"
      end
    end

    Then
    config.declarations[0].requirement == Requirement.parse("^3.11")
  end

  test "gh refuses the requirement said twice" do
    When "giving both the positional and tag:"
    Dev::Deps.define do
      group :project do
        gh "json", "^3.11", github: "nlohmann/json", tag: "v3.11.3"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::TwoRequirementsError
  end

  test "gh rejects a dep naming neither tag: nor sha:" do
    When "declaring with no version at all"
    Dev::Deps.define do
      group :project do
        gh "json", github: "nlohmann/json"
      end
    end

    Then "a gh pin never floats to the latest release"
    raises Dev::Deps::GroupDSL::MissingRefError
  end

  test "steam() produces a ScopedDeclaration with steam integration" do
    When "defining a steam dep in the integration group"
    config = Dev::Deps.define do
      group :integration do
        steam "SatisfactoryServer", app: 1690800
      end
    end

    Then "app id and branch are the source, the requirement is Any, the one depot materializes under its target"
    decl = config.declarations[0]
    decl.name == "SatisfactoryServer"
    decl.integration == :steam
    decl.scope.group == :integration
    decl.coordinate == Dev::Deps::SteamBranch.new(app: "1690800", branch: "public")
    decl.requirement.any?
    decl.options == {}
    !decl.materialization.key?("install_dir")
    decl.materialization == { "targets" => { "SatisfactoryServer-linux64" => {} } }
  end

  test "steam() accepts an explicit buildid pin" do
    When "defining a steam dep with a pinned buildid"
    config = Dev::Deps.define do
      group :integration do
        steam "SatisfactoryServer", app: 1690800, buildid: "15321746"
      end
    end

    Then "the buildid is the exact requirement"
    config.declarations[0].requirement == Requirement::Exact.new(version: "15321746")
  end

  test "steam() branch: lands in the source coordinate" do
    When
    config = Dev::Deps.define do
      group :integration do
        steam "SatisfactoryServer", app: 1690800, branch: "experimental"
      end
    end

    Then
    config.declarations[0].coordinate == Dev::Deps::SteamBranch.new(app: "1690800", branch: "experimental")
  end

  test "steam() refuses the requirement said twice" do
    When "giving both the positional and buildid:"
    Dev::Deps.define do
      group :integration do
        steam "SatisfactoryServer", "= 15321746", app: 1690800, buildid: "15321746"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::TwoRequirementsError
  end

  test "install_dir: is refused with the migration spelled out — the store owns placement" do
    When "declaring a tree dep with the retired option"
    error = assert_raises(Dev::Deps::GroupDSL::InstallDirRemovedError) do
      Dev::Deps.define do
        group :game do
          gh "UnrealEngine", github: "d3mlabs/unreal-engine", tag: "5.8.0-wine-8",
            assets: "*.tar.zst.*", install_dir: "~/.dev/engines/ue5"
        end
      end
    end

    Then "the message names the dep, where the store puts it now, and how to move an existing tree"
    error.message.include?("gh \"UnrealEngine\"")
    error.message.include?("~/.dev/gh/d3mlabs/unreal-engine/")
    error.message.include?("mv ~/.dev/engines/ue5/<version> ~/.dev/gh/d3mlabs/unreal-engine/")
  end

  test "egs() declares Epic's BuildPatchTool by its public zip unless a url: names a mirror (dev#426)" do
    When "declaring the tool, once bare and once from a mirror"
    config = Dev::Deps.define do
      egs
      egs "BuildPatchToolMirror", url: "https://mirror.example.com/BuildPatchTool.zip", host: :darwin
    end

    Then "the url is the coordinate, nothing is asked, and host: scopes the pin as for any verb"
    bare, mirrored = config.declarations
    [bare.name, bare.integration, bare.coordinate, bare.requirement, bare.options, bare.materialization] ==
      ["BuildPatchTool", :egs, Dev::Deps::Url.new(url: Dev::Deps::BuildPatchTool::DOWNLOAD_URL), Requirement::Any.new, {}, {}]
    [mirrored.name, mirrored.coordinate, mirrored.scope.host] ==
      ["BuildPatchToolMirror", Dev::Deps::Url.new(url: "https://mirror.example.com/BuildPatchTool.zip"), :darwin]
  end

  test "install_dir: is refused on egs, naming its place" do
    When
    error = assert_raises(Dev::Deps::GroupDSL::InstallDirRemovedError) do
      Dev::Deps.define { egs "BuildPatchTool", install_dir: "~/.dev/bpt" }
    end

    Then
    error.message.include?("~/.dev/egs/BuildPatchTool/")
  end

  test "install_dir: is refused on steam and wwise too, each naming its own place" do
    When "declaring each with the retired option"
    steam_error = assert_raises(Dev::Deps::GroupDSL::InstallDirRemovedError) do
      Dev::Deps.define do
        group :integration do
          steam "SatisfactoryServer", app: 1690800, install_dir: "~/.dev/satisfactory-server"
        end
      end
    end
    wwise_error = assert_raises(Dev::Deps::GroupDSL::InstallDirRemovedError) do
      Dev::Deps.define do
        group :build do
          wwise "Wwise", sdk: "2023.1.14.8770", integration: "2023.1.14.3555", ue: "5.6", install_dir: "~/.dev/wwise"
        end
      end
    end

    Then
    steam_error.message.include?("~/.dev/steam/1690800/")
    wwise_error.message.include?("~/.dev/wwise/")
  end

  test "brew with the retired post_install: still carries the hook on the declaration, outside the options, with a note naming the row" do
    Given "a post_install callable"
    hook = ->(name, opts) {}

    When "defining a brew dep with post_install"
    config = Dev::Deps.define do
      group :build do
        brew "wwise-cli", tap: "d3mlabs/d3mlabs", post_install: hook
      end
    end

    Then
    decl = config.declarations[0]
    decl.name == "wwise-cli"
    decl.integration == :brew
    decl.coordinate == Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")
    decl.post_install == hook
    decl.options == {}
    config.deprecations == [
      'deprecated: brew "wwise-cli" runs a post_install: hook — the manifest says what, never how; ' \
        "move it to a dev.yml target with a `builder:` whose `deps:` names the row's group, and drop post_install:. " \
        "A coming dev release refuses it.",
    ]
  end

  test "cmake commit: is an address — full SHA to the revision slot, requirement stays Any" do
    When "pinning a commit"
    config = Dev::Deps.define do
      group :project do
        cmake "opencell", github: "d3mlabs/opencell",
          commit: "ee3042f8b0279856061f91069a487e4ed6f69475"
      end
    end

    Then
    decl = config.declarations[0]
    decl.revision == "ee3042f8b0279856061f91069a487e4ed6f69475"
    decl.requirement.any?
  end

  test "cmake tag: and branch: are exact refs; the positional ranges over version tags" do
    When
    config = Dev::Deps.define do
      group :project do
        cmake "fmt", github: "fmtlib/fmt", tag: "11.0.2"
        cmake "spdlog", github: "gabime/spdlog", branch: "v1.x"
        cmake "googletest", "^1.17", github: "google/googletest"
      end
    end

    Then
    config.declarations.map(&:requirement) == [
      Requirement::Exact.new(version: "11.0.2"),
      Requirement::Exact.new(version: "v1.x"),
      Requirement.parse("^1.17"),
    ]
    config.declarations.map(&:options) == [{}, {}, {}]
  end

  test "cmake refuses the requirement said twice" do
    When
    Dev::Deps.define do
      group :project do
        cmake "fmt", "^11.0", github: "fmtlib/fmt", tag: "11.0.2"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::TwoRequirementsError
  end

  test "cmake rejects a short commit — no more silent resolve-as-tag fallthrough" do
    When "pinning an abbreviated SHA"
    Dev::Deps.define do
      group :project do
        cmake "opencell", github: "d3mlabs/opencell", commit: "ee3042f8b027"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::InvalidRevisionError
  end

  test "cmake rejects a git dep naming no ref at all" do
    When "declaring with neither tag:, branch:, nor commit:"
    Dev::Deps.define do
      group :project do
        cmake "boost", github: "boostorg/boost"
      end
    end

    Then "an unconstrained git universe would pin an arbitrary ref"
    raises Dev::Deps::GroupDSL::MissingRefError
  end

  test "cmake raises EmptyNameError for empty name" do
    When "defining a cmake dep with empty name"
    Dev::Deps.define do
      group :project do
        cmake "", url: "https://example.com"
      end
    end

    Then
    raises Dev::Deps::GroupDSL::EmptyNameError
  end

  test "brew \"llvm@18\", version: \"18\" and \"~18\" are one declaration" do
    When "spelling the 18 line three ways"
    config = Dev::Deps.define do
      group :build do
        brew "llvm@18"
        brew "llvm", version: "18"
        brew "llvm", "~18"
      end
    end

    Then "each is llvm asking ~18 — the suffix is sugar, never the name"
    declarations = config.declarations.map(&:declaration)
    declarations.uniq.size == 1
    declarations[0].name == "llvm"
    declarations[0].integration == :brew
    declarations[0].requirement == Requirement.parse("~18")
    declarations[0].options == {}
  end

  test "brew \"python@3.12\" asks the 3.12 line" do
    When
    config = Dev::Deps.define { brew "python@3.12" }

    Then
    config.declarations[0].name == "python"
    config.declarations[0].requirement == Requirement.parse("~3.12")
  end

  test "brew refuses the requirement said twice: #{spelling}" do
    When "a formula's line is spelled two ways at once"
    Dev::Deps.define do
      public_send(:brew, *args, **kwargs)
    end

    Then
    raises Dev::Deps::BrewAsk::TwoRequirementsError

    Where
    spelling                  | args                   | kwargs
    "@ suffix and version:"   | ["llvm@18"]            | { version: "18" }
    "@ suffix and positional" | ["llvm@18", "~18"]     | {}
    "version: and positional" | ["llvm", "~18"]        | { version: "18" }
  end

  test "brew cask: routes to :cask and keeps the name whole — a versioned cask is its own name" do
    When
    config = Dev::Deps.define do
      brew "temurin@21", cask: true
    end

    Then
    decl = config.declarations[0]
    decl.integration == :cask
    decl.name == "temurin@21"
    decl.requirement.any?
  end

  test "brew in an env block reads the same spellings" do
    When
    config = Dev::Deps.define do
      group :build do
        env :ci do
          brew "llvm@18", tap: "d3mlabs/d3mlabs"
        end
      end
    end

    Then
    decl = config.declarations[0]
    decl.name == "llvm"
    decl.requirement == Requirement.parse("~18")
    decl.coordinate == Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")
    decl.scope.env == "ci"
  end

  test "brew raises EmptyNameError for empty name" do
    When "defining a brew dep with empty name"
    Dev::Deps.define do
      group :build do
        brew ""
      end
    end

    Then
    raises Dev::Deps::GroupDSL::EmptyNameError
  end

  test "declarations span multiple groups" do
    When "defining deps in app and test groups"
    config = Dev::Deps.define do
      group :project do
        cmake "boost", tag: "boost-1.90.0"
      end
      group :test do
        cmake "googletest", tag: "v1.17.0"
      end
    end

    Then
    config.declarations.size == 2
    config.declarations[0].scope.group == :project
    config.declarations[1].scope.group == :test
  end

  test "user-defined groups produce declarations with custom group names" do
    When "defining a custom group"
    config = Dev::Deps.define do
      group :deploy do
        cmake "deploy_tool", tag: "v1.0"
      end
    end

    Then
    config.declarations.size == 1
    config.declarations[0].scope.group == :deploy
  end

  test "the retired post_install: is still extracted from a spec onto the declaration, with a note naming the verb and row" do
    Given "a lambda post_install hook"
    hook = ->(dep, root) {}

    When "defining a cmake dep with post_install"
    config = Dev::Deps.define do
      group :test do
        cmake "googletest", github: "google/googletest", tag: "v1.17.0",
          post_install: hook
      end
    end

    Then
    decl = config.declarations[0]
    decl.post_install == hook
    !decl.options.key?("post_install")
    config.deprecations.size == 1
    config.deprecations[0].start_with?('deprecated: cmake "googletest" runs a post_install: hook')
  end

  test "post_install defaults to nil when not specified, and the manifest carries no note" do
    When "defining a cmake dep without post_install"
    config = Dev::Deps.define do
      group :project do
        cmake "boost", tag: "boost-1.90.0"
      end
    end

    Then
    config.declarations[0].post_install.nil?
    config.deprecations == []
  end

  test "last_config returns the most recently defined config" do
    When "defining a config"
    config = Dev::Deps.define do
      group :project do
        cmake "mylib", tag: "v1.0"
      end
    end

    Then "last_config matches the returned config"
    Dev::Deps.last_config == config
    Dev::Deps.last_config.declarations.size == 1
    Dev::Deps.last_config.declarations[0].name == "mylib"
  end

  # -- the export rule (ADR-0011): ungrouped declarations export, grouped ones are private --

  test "every declaration verb works ungrouped, in the default group, and exports" do
    When "declaring #{verb} at the top level"
    config = Dev::Deps.define do
      public_send(verb, *args, **kwargs)
    end

    Then "one declaration in the default group, and it is the manifest's one export"
    config.declarations.size == 1
    config.declarations[0].scope.group == Dev::Deps::Scope::ROOT_GROUP
    config.exports == config.declarations

    Where
    verb      | args                      | kwargs
    :brew     | ["xcodes"]                | {}
    :brew     | ["wwise-cli"]             | { tap: "d3mlabs/d3mlabs" }
    :cmake    | ["boost"]                 | { url: "https://example.com/boost.tar.gz" }
    :custom   | ["thing"]                 | { integration: :thing }
    :ficsit   | ["SML"]                   | {}
    :gem      | ["rake"]                  | {}
    :gh       | ["acme/tool"]             | { tag: "v1.0.0", assets: "*.tar.gz" }
    :luarocks | ["luaunit"]               | {}
    :pip      | ["black"]                 | {}
    :steam    | ["SatisfactoryServer"]    | { app: 1690800 }
    :wwise    | ["Wwise"]                 | { sdk: "2023.1.14.8770", integration: "2023.1.14.3555", ue: "5.6" }
    :xcode    | ["26.1.1"]                | {}
  end

  test "grouped declarations are declared but never exported — a library's groups are its private business" do
    When "mixing grouped and ungrouped lines"
    config = Dev::Deps.define do
      brew "xcodes"
      group :build do
        brew "ccache"
        env :ci do
          brew "jq"
        end
      end
      gem "rake"
    end

    Then "all four declare, in written order; only the ungrouped two export"
    config.declarations.map(&:name) == ["xcodes", "ccache", "jq", "rake"]
    config.exports.map(&:name) == ["xcodes", "rake"]
    config.exports.map { |decl| decl.scope.group }.uniq == [Dev::Deps::Scope::ROOT_GROUP]
  end

  test "a group block named for the root group declares into it: `group :project` is the root group spelled out" do
    When "a manifest declares the same formula ungrouped and inside the block"
    config = Dev::Deps.define do
      brew "xcodes"
      group :project do
        brew "jq"
      end
    end

    Then "both land in the root group, so the lock holds them alike"
    config.declarations.map { |decl| decl.scope.group }.uniq == [Dev::Deps::Scope::ROOT_GROUP]
  end

  test "`group :app` is an ordinary group of its own, not the root under its former name" do
    When "a manifest declares a formula ungrouped and another in `app`"
    config = Dev::Deps.define do
      brew "xcodes"
      group :app do
        brew "jq"
      end
    end

    Then "jq is in `app`, private like any grouped line; xcodes alone is the root's"
    config.declarations.map { |decl| [decl.name, decl.scope.group] } == [["xcodes", :project], ["jq", :app]]
    config.exports.map(&:name) == ["xcodes"]
  end

  test "a per-declaration host survives an ungrouped line — the only scoping an export carries" do
    When "declaring a Mac-only formula at the top level"
    config = Dev::Deps.define { brew "xcodes", host: :darwin }

    Then
    config.exports[0].scope.host == :darwin
    config.exports[0].scope.env.nil?
  end

  test "env is not a top-level verb — an env never propagates, so an ungrouped env block would contradict itself" do
    When "opening an env block at the top level"
    Dev::Deps.define do
      env :ci do
        brew "jq"
      end
    end

    Then
    raises NoMethodError
  end

  test "the toolchain directives never export — a library does not pick the project's ruby" do
    When "a manifest sets ruby, python and declares a formula"
    config = Dev::Deps.define do
      ruby "4.0.1"
      python "3.12"
      brew "jq"
    end

    Then "the interpreters are declarations of the project, not in the exports"
    config.declarations.map(&:name) == ["ruby", "python", "jq"]
    config.exports.map(&:name) == ["jq"]
  end

  test "ruby mints a :ruby declaration against the d3mlabs tap's ruby@ family: #{description}" do
    When "a manifest declares a Ruby"
    config = Dev::Deps.define { ruby version }
    declaration = config.declarations.fetch(0)

    Then "one declaration named ruby, resolved over the tap's ruby@X.Y.Z formulae with a rubygems requirement"
    declaration.name == "ruby"
    declaration.integration == :ruby
    declaration.coordinate == Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")
    declaration.requirement == Requirement.parse(requirement)
    declaration.scope.group == Dev::Deps::Scope::ROOT_GROUP
    # The tap is registered for the install, so no tap line is needed.
    config.taps.map(&:name) == ["d3mlabs/d3mlabs"]

    Where
    description                         | version   | requirement
    "an exact patch pins it"            | "4.0.5"   | "4.0.5"
    "a requirement passes through"      | "^4.0"    | "^4.0"
    "a minor means any patch of it"     | "4.0"     | "~4.0"
    "a symbol reads as its string"      | :"4.0.6"  | "4.0.6"
  end

  test "ruby leaves a tap the manifest declares itself alone" do
    When "the manifest taps d3mlabs with its own URL first"
    config = Dev::Deps.define do
      tap "d3mlabs/d3mlabs", url: "file:///tmp/tap"
      ruby "4.0.5"
    end

    Then
    config.taps.map { |tap| [tap.name, tap.url.to_s] } == [["d3mlabs/d3mlabs", "file:///tmp/tap"]]
  end

  test "python mints a :python declaration selecting core's python@minor" do
    When "a manifest declares a Python minor"
    config = Dev::Deps.define { python "3.12" }
    declaration = config.declarations.fetch(0)

    Then "one declaration named python, the minor as the formula suffix, no tap (homebrew/core is the channel)"
    declaration.name == "python"
    declaration.integration == :python
    declaration.coordinate.nil?
    declaration.requirement == Requirement.parse("~3.12")
    config.taps.empty?
  end

  test "ruby and python declare inside a group: the group's scope and host, the ruby tap registered, still never exported (dev#823)" do
    When "a manifest puts the Python with the pip pins that need it, and a Ruby in a host-pinned group"
    config = Dev::Deps.define do
      group :style do
        python "3.12"
        pip "clang-format", "18.1.8"
      end
      group :tooling, host: :linux do
        ruby "4.0.6"
      end
      brew "jq"
    end

    Then "each interpreter is a declaration of its group"
    python, clang_format, ruby, jq = config.declarations
    python.name == "python"
    python.integration == :python
    python.scope.group == :style
    clang_format.scope.group == :style
    ruby.integration == :ruby
    ruby.scope.group == :tooling
    ruby.scope.host == :linux
    ruby.requirement == Requirement.parse("4.0.6")
    jq.scope.group == Dev::Deps::Scope::ROOT_GROUP
    # The tap a grouped ruby resolves against is registered as an ungrouped one's is; the interpreters stay out of the exports.
    config.taps.map(&:name) == ["d3mlabs/d3mlabs"]
    config.exports.map(&:name) == ["jq"]
  end

  test "an unknown top-level verb is still a NoMethodError" do
    When "calling nonsense at the top level"
    Dev::Deps.define { frobnicate "x" }

    Then
    raises NoMethodError
  end

  test "a `host :<os>` block: its rows and groups exist in that host's environment; rows outside every block are universal (dev#875)" do
    When "a manifest with a Mac host block beside universal rows"
    config = Dev::Deps.define do
      brew "zstd"
      host :darwin do
        xcode "26.1.1"
        group :editor do
          gh "UnrealEngineMac", github: "o/ue", tag: "5.8-mac-1", assets: "UE-Editor-Mac.tar.zst.*"
          env :ci do
            brew "jq"
          end
        end
      end
      group :build do
        brew "cmake"
      end
    end

    Then "each row carries the block it is written in, in declaration order; the retired host stamp stays nil"
    darwin = Dev::Deps::Environment::Host.new(os: :darwin)
    config.declarations.map { |d| [d.name, d.scope.group, d.scope.environment, d.scope.env] } == [
      ["zstd", :project, nil, nil],
      ["xcode", :project, darwin, nil],
      ["UnrealEngineMac", :editor, darwin, nil],
      ["jq", :editor, darwin, "ci"],
      ["cmake", :build, nil, nil],
    ]
    config.declarations.all? { |d| d.scope.host.nil? }
    config.exports.map(&:name) == ["zstd", "xcode"]
    config.deprecations == []
  end

  test "a `host` block names an OS dev runs on as a host" do
    When
    Dev::Deps.define { host :windows do brew "jq" end }

    Then
    error = raises(Dev::Deps::Environment::UnknownHostError)
    error.message.include?("`host :windows`")
  end

  test "rows and groups inside an `image` block exist in the image's environment; `apt` still makes the image" do
    When
    config = Dev::Deps.define do
      image "app-linux", from: "ghcr.io/o/base:1" do
        apt "lib32gcc-s1"
        group :build do
          gh "MsvcWine", github: "o/toolchains", tag: "t2", assets: "msvc-wine-linux-x86_64.tar.zst.*"
        end
        ruby "4.0.6"
      end
    end

    Then
    image = config.declarations.find { |d| d.integration == :image }
    image.materialization["apt"] == ["lib32gcc-s1"]
    image.scope.environment.nil?
    rows = config.declarations.reject { |d| d.integration == :image }
    rows.map { |d| [d.name, d.scope.group, d.scope.environment] } == [
      ["MsvcWine", :build, Dev::Deps::Environment::Image.new(name: "app-linux")],
      ["ruby", :project, Dev::Deps::Environment::Image.new(name: "app-linux")],
    ]
    config.taps.map(&:name) == [Dev::Deps::GroupDSL::RUBY_TAP]
  end

  test "environment blocks are top level: `#{inner}` inside `#{outer}` is refused" do
    When
    Dev::Deps.define do
      send(outer, *outer_args, **outer_kwargs) do
        send(inner, *inner_args, **inner_kwargs) { brew "jq" }
      end
    end

    Then
    error = raises(Dev::Deps::EnvironmentRows::NestedEnvironmentError)
    error.message.include?("top level")

    Where
    outer  | outer_args    | outer_kwargs                      | inner  | inner_args | inner_kwargs
    :host  | [:darwin]     | {}                                | :host  | [:linux]   | {}
    :host  | [:darwin]     | {}                                | :image | ["x"]      | { from: "ghcr.io/o/b:1" }
    :image | ["x"]         | { from: "ghcr.io/o/b:1" }         | :host  | [:linux]   | {}
    :image | ["x"]         | { from: "ghcr.io/o/b:1" }         | :image | ["y"]      | { from: "ghcr.io/o/b:1" }
  end

  test "the `host:` keyword is read for one release more with a note naming the block form: #{where}" do
    When
    config = case where
    when :group then Dev::Deps.define { group(:build, host: :linux) { brew "cmake" } }
    when :row then Dev::Deps.define { gh "SML", github: "o/sml", tag: "v1", host: :linux }
    when :brew_row then Dev::Deps.define { brew "xcodes", host: :linux }
    end

    Then "the row still carries the stamp, and the manifest has the note"
    config.declarations[0].scope.host == :linux
    config.deprecations == [note]

    Where
    where | note
    :group | "deprecated: group :build's host: :linux is retired — a row is installed where it is written: wrap the group in `host :linux do … end`, or in the `image \"<name>\" do … end` block of the environment that needs it"
    :row | "deprecated: host: :linux on gh \"SML\" is retired — write the row inside `host :linux do … end`, or inside the `image \"<name>\" do … end` block of the environment that needs it"
    :brew_row | "deprecated: host: :linux on brew \"xcodes\" is retired — write the row inside `host :linux do … end`, or inside the `image \"<name>\" do … end` block of the environment that needs it"
  end

  test "the `host:` keyword inside an environment block is refused: the block places the row" do
    When
    Dev::Deps.define do
      host :darwin do
        send(verb, *args, **kwargs)
      end
    end

    Then
    error = raises(Dev::Deps::GroupDSL::HostKeywordInBlockError)
    error.message.include?("host :darwin")
    error.message.include?("host: :linux")

    Where
    verb   | args      | kwargs
    :gh    | ["SML"]   | { github: "o/sml", tag: "v1", host: :linux }
    :brew  | ["jq"]    | { host: :linux }
    :group | [:build]  | { host: :linux }
  end

  test "#{error} is a Deps::ManifestError: what dependencies.rb says wrong reaches the CLI boundary as a `dev:` line, never a backtrace (dev#886)" do
    Expect "ManifestError is a RuntimeError, the class Runner#exit_for prints and exits 1 on"
    error.ancestors.include?(Dev::Deps::ManifestError)
    Dev::Deps::ManifestError.superclass == RuntimeError

    Where
    error
    Dev::Deps::ManifestNotFoundError
    Dev::Deps::UndefinedManifestError
    Dev::Deps::DSL::ReservedImageNameError
    Dev::Deps::EnvironmentRows::NestedEnvironmentError
    Dev::Deps::Environment::UnknownHostError
    Dev::Deps::ImageDSL::InvalidPackageNameError
    Dev::Deps::ImageDSL::UnknownTargetPlatformError
    Dev::Deps::BrewAsk::TwoRequirementsError
    Dev::Deps::EnvDSL::EmptyNameError
    Dev::Deps::GroupDSL::EmptyNameError
    Dev::Deps::GroupDSL::InvalidRevisionError
    Dev::Deps::GroupDSL::MissingRefError
    Dev::Deps::GroupDSL::TwoRequirementsError
    Dev::Deps::GroupDSL::AssetsAtCommitError
    Dev::Deps::GroupDSL::AssetsWithBuildError
    Dev::Deps::GroupDSL::SpellingWithoutAssetsError
    Dev::Deps::GroupDSL::InstallDirRemovedError
    Dev::Deps::GroupDSL::AptOutsideImageError
    Dev::Deps::GroupDSL::HostKeywordInBlockError
    Dev::Deps::GroupDSL::TargetNotOfDependencyError
    Dev::Deps::GroupDSL::SeveralDepotTargetsError
    Dev::Deps::GroupDSL::UnknownPlatformSpellingError
  end
end

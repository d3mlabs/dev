# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ConfigTest < Minitest::Test
  Requirement = Dev::Deps::Requirement

  test "define records the ruby directive as a :ruby declaration" do
    When
    config = Dev::Deps.define { ruby "4.0.5" }

    Then
    config.declarations.map { |d| [d.name, d.integration, d.requirement] } == [["ruby", :ruby, Requirement.parse("= 4.0.5")]]
  end

  test "define registers gems as bundler declarations with optional version" do
    When
    config = Dev::Deps.define do
      gem "cli-ui"
      gem "rake", "^13.0"
    end

    Then
    gems = config.declarations.select { |d| d.integration == :bundler }
    gems.size == 2
    gems[0].name == "cli-ui"
    gems[0].scope.group == Dev::Deps::Scope::ROOT_GROUP
    gems[0].requirement.any?
    gems[1].name == "rake"
    gems[1].requirement == Requirement.parse("^13.0")
  end

  test "define registers group-scoped gems with the group as bundler group" do
    When
    config = Dev::Deps.define do
      group :test do
        gem "minitest", "^5.0"
      end
    end

    Then
    decl = config.declarations.find { |d| d.name == "minitest" }
    decl.integration == :bundler
    decl.scope.group == :test
    decl.requirement == Requirement.parse("^5.0")
  end

  test "define carries the DSL's deprecation lines: one per retired keyword used, none for a current manifest" do
    When "defining a manifest that still says a group platform:, and one that does not"
    retired = Dev::Deps.define do
      group :integration, platform: "LinuxServer" do
        ficsit "SML", version: "^3.12.0"
      end
    end
    current = Dev::Deps.define { ficsit "SML", version: "^3.12.0" }

    Then
    retired.deprecations.size == 1
    retired.deprecations[0].start_with?("deprecated: group :integration's platform: \"LinuxServer\" is retired")
    current.deprecations == []
  end

  test "define registers taps as Tap objects" do
    When
    config = Dev::Deps.define do
      tap "d3mlabs/d3mlabs"
      tap "local/tap", url: "file://./brew-tap"
    end

    Then
    taps = config.taps
    taps.size == 2
    taps[0].is_a?(Dev::Deps::Tap)
    taps[0].name == "d3mlabs/d3mlabs"
    taps[0].url.nil?
    taps[1].name == "local/tap"
    taps[1].url == URI("file://./brew-tap")
  end

  test "Tap#local? returns true for file:// taps" do
    When
    config = Dev::Deps.define do
      tap "remote/tap"
      tap "local/tap", url: "file://./brew-tap"
    end

    Then
    local_taps = config.taps.select(&:local?)
    local_taps.size == 1
    local_taps[0].name == "local/tap"
  end

  test "define build group with brew formulae" do
    When
    config = Dev::Deps.define do
      group :build do
        brew "ccache"
        brew "cmake"
        brew "powershell", version: "7.4.0", tap: "d3mlabs/d3mlabs"
      end
    end

    Then "each formula is a :brew declaration in the build group; tap is the coordinate, version: the line asked"
    decls = config.declarations
    decls.size == 3
    decls.map(&:name) == %w[ccache cmake powershell]
    decls.all? { |d| d.integration == :brew && d.scope.group == :build }
    decls[0].requirement.any?
    decls[0].coordinate.nil?
    decls[2].requirement == Requirement.parse("~7.4.0")
    decls[2].coordinate == Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")
  end

  test "define build group with env-specific brew" do
    When
    config = Dev::Deps.define do
      group :build do
        brew "cmake"
        env :ci do
          brew "ruby"
        end
        env :dev do
          brew "powershell", cask: true
        end
      end
    end

    Then "env is a scope field; cask: routes to the :cask integration"
    by_name = config.declarations.to_h { |d| [d.name, d] }
    by_name.keys.sort == %w[cmake powershell ruby]
    by_name["cmake"].scope.env.nil?
    by_name["ruby"].scope.env == "ci"
    by_name["ruby"].integration == :brew
    by_name["powershell"].scope.env == "dev"
    by_name["powershell"].integration == :cask
    by_name["powershell"].requirement.any?
  end

  test "define a project-group block with cmake deps produces declarations" do
    When
    config = Dev::Deps.define do
      group :project do
        cmake "boost",
          url: "https://example.com/boost.tar.gz",
          tag: "boost-1.90.0",
          cmake_targets: ["stacktrace"],
          cmake_namespace: "Boost::"
        cmake "cereal",
          repo: "https://github.com/USCiLab/cereal",
          tag: "v1.3.2"
      end
    end

    Then "the url dep rides :url with the tag as a label; the git dep rides :cmake"
    decls = config.declarations.select { |d| d.scope.group == :project }
    decls.size == 2

    decls[0].name == "boost"
    decls[0].integration == :url
    decls[0].coordinate == Dev::Deps::Url.new(url: "https://example.com/boost.tar.gz")
    decls[0].requirement.any?
    decls[0].materialization["version_label"] == "boost-1.90.0"
    decls[0].materialization["cmake_targets"] == ["stacktrace"]
    decls[0].materialization["cmake_namespace"] == "Boost::"

    decls[1].name == "cereal"
    decls[1].integration == :cmake
    decls[1].coordinate == Dev::Deps::GitRemote.new(url: "https://github.com/USCiLab/cereal")
    decls[1].requirement == Requirement::Exact.new(version: "v1.3.2")
  end

  test "define test group with cmake_targets riding materialization" do
    When
    config = Dev::Deps.define do
      group :test do
        cmake "googletest",
          repo: "https://github.com/google/googletest",
          tag: "v1.17.0",
          cmake_targets: ["gtest", "gmock"]
      end
    end

    Then "install instructions never pollute the options"
    decl = config.declarations.find { |d| d.name == "googletest" }
    decl.materialization["cmake_targets"] == ["gtest", "gmock"]
    decl.requirement == Requirement::Exact.new(version: "v1.17.0")
    decl.options == {}
  end

  test "an empty definition declares nothing, and spells nothing retired" do
    When
    config = Dev::Deps.define {}

    Then
    config.declarations == []
    config.taps == []
    config.deprecations == []
  end

  test "declarations are the only dependency surface: no per-group table" do
    When
    config = Dev::Deps.define do
      group :build do
        brew "cmake"
      end
    end

    Then "the legacy groups projection is gone from Config and the DSL"
    !config.respond_to?(:group)
    !config.respond_to?(:groups)
    !Dev::Deps::DSL.new.respond_to?(:groups)
  end

  test "cmake dep with commit pin lands as the declaration's revision" do
    When
    config = Dev::Deps.define do
      group :project do
        cmake "entityx",
          repo: "https://github.com/alecthomas/entityx",
          commit: "ee3042f8b0279856061f91069a487e4ed6f69475"
      end
    end

    Then "the address rides the revision slot, never the requirement"
    decl = config.declarations.find { |d| d.name == "entityx" }
    decl.revision == "ee3042f8b0279856061f91069a487e4ed6f69475"
    decl.requirement.any?
  end

  test "brew rides the lockfile pipeline as declarations, in and out of env blocks" do
    When
    config = Dev::Deps.define do
      group :build do
        brew "cmake"
        brew "powershell", version: "7.4.0", tap: "d3mlabs/d3mlabs"
        env :ci do
          brew "ruby"
        end
      end
    end

    Then "the host's dev deps install and the image build read the same declarations"
    brew_decls = config.declarations.select { |d| d.integration == :brew }
    brew_decls.map(&:name).sort == %w[cmake powershell ruby]
    brew_decls.all? { |d| d.scope.group == :build }
    brew_decls.find { |d| d.name == "powershell" }.coordinate == Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")
    # env is a first-class declaration field, never smuggled into the options.
    brew_decls.find { |d| d.name == "ruby" }.scope.env == "ci"
    brew_decls.find { |d| d.name == "ruby" }.options["env"].nil?
  end
end

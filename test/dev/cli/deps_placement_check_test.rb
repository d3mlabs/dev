# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/deps_placement_check"
require "dev/cli/placement_binder"
require "dev/cli/project_images"
require "dev/cli/target_declaration_parser"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "fileutils"
require "pathname"
require "tmpdir"

# The check that follows binding: a target's `deps:` must exist where the
# target is placed. Over a real temp checkout's deps.lock, bound by the
# binder, so the placements are the ones the composition root checks.
transform!(RSpock::AST::Transformation)
class Dev::Cli::DepsPlacementCheckTest < Minitest::Test
  def setup
    @root = Pathname(Dir.mktmpdir("deps-placement-check"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  test "a group exists where the target is placed: in its image, on its platform's host, as a universal row, or as a half in each environment (dev#879)" do
    Given "cellbound-3d's lock: game in the image, editor on the Mac host, build universal plus an image half, and its targets placed accordingly"
    lock(
      image_pin("cellbound-3d-linux"),
      pin("zstd", :brew, group: :build),
      pin("MsvcWine", :gh, group: :build, environments: { "image" => ["cellbound-3d-linux"] }),
      pin("UnrealEngine", :gh, group: :game, environments: { "image" => ["cellbound-3d-linux"] }),
      pin("UnrealEngineMac", :gh, group: :editor, environments: { "host" => ["darwin"] }),
      pin("shellcheck", :brew, group: :shell, environments: { "host" => ["linux"] }),
    )
    targets = parse_targets(
      "cellbound-3d" => {
        "platforms" => ["win64", "linux64"], "configs" => ["dev", "release"], "environment" => "cellbound-3d-linux",
        "builder" => "./bin/build", "deps" => ["build", "project", "game"],
      },
      "cellbound-3d-editor" => {
        "builder" => "./bin/build-editor",
        "platforms" => {
          "linux64" => { "environment" => "cellbound-3d-linux", "deps" => ["build", "project", "game"] },
          "macos" => { "environment" => "host", "deps" => ["build", "project", "editor"] },
        },
      },
      "lint" => { "run" => "./bin/lint.sh", "environment" => "host", "deps" => ["shell"] },
      "style" => { "run" => "./bin/style.sh", "environment" => "host", "deps" => ["missing"] },
    )

    When
    check.check!(bind(targets))

    Then "nothing is refused: a platform-less host target may land on either OS, and a group the lock does not pin is the closure's refusal"
    true
  end

  test "a group held only in other environments is refused naming the target, the group and the holders (dev#879)" do
    Given "the editor group exists only on the Mac host, and the editor's linux64 build in the image names it"
    lock(
      image_pin("cellbound-3d-linux"),
      pin("UnrealEngineMac", :gh, group: :editor, environments: { "host" => ["darwin"] }),
      pin("xcode", :xcode, group: :editor, environments: { "host" => ["darwin"] }),
    )
    targets = parse_targets(
      "cellbound-3d-editor" => {
        "builder" => "./bin/build-editor",
        "platforms" => {
          "linux64" => { "environment" => "cellbound-3d-linux", "deps" => ["build", "project", "editor"] },
          "macos" => { "environment" => "host", "deps" => ["build", "project", "editor"] },
        },
      },
    )

    When
    check.check!(bind(targets))

    Then
    error = raises(Dev::Cli::DepsPlacementCheck::GroupHeldElsewhereError)
    error.message.include?("`cellbound-3d-editor-linux64`: `deps:` names `editor`, which exists only in `host :darwin`")
    error.message.include?("the target is placed in `image \"cellbound-3d-linux\"`")
    error.message.include?("declare the group's rows there (or outside every block) in dependencies.rb and `dev deps update`")
  end

  test "a host target of a platform lands on that platform's host: a macos target naming the image's group is refused, listing every holder (dev#879)" do
    Given "game held in the Linux host and the image, named by a macos host target"
    lock(
      image_pin("cellbound-3d-linux"),
      pin("UnrealEngine", :gh, group: :game, environments: { "host" => ["linux"], "image" => ["cellbound-3d-linux"] }),
    )
    targets = parse_targets(
      "opencell" => { "platforms" => ["macos"], "environment" => "host", "run" => "./bin/opencell", "deps" => ["game"] },
    )

    When
    check.check!(bind(targets))

    Then
    error = raises(Dev::Cli::DepsPlacementCheck::GroupHeldElsewhereError)
    error.message.include?("`opencell-macos`: `deps:` names `game`, which exists only in `host :linux`, `image \"cellbound-3d-linux\"`")
    error.message.include?("the target is placed in `host :darwin`")
  end

  test "a platform-less host target may land on either host OS: a group held in neither is refused, one held in either is not (dev#879)" do
    Given "game in the image alone, shell on the Linux host alone"
    lock(
      image_pin("cellbound-3d-linux"),
      pin("UnrealEngine", :gh, group: :game, environments: { "image" => ["cellbound-3d-linux"] }),
      pin("shellcheck", :brew, group: :shell, environments: { "host" => ["linux"] }),
    )
    targets = parse_targets(
      "lint" => { "run" => "./bin/lint.sh", "environment" => "host", "deps" => ["shell"] },
      "cook" => { "run" => "./bin/cook.sh", "environment" => "host", "deps" => ["game"] },
    )

    When
    check.check!(bind(targets))

    Then
    error = raises(Dev::Cli::DepsPlacementCheck::GroupHeldElsewhereError)
    error.message.include?("`cook`: `deps:` names `game`, which exists only in `image \"cellbound-3d-linux\"`")
    error.message.include?("the target is placed in `host :darwin` or `host :linux`")
  end

  test "a win64 target on the host lands on no host dev runs on, so nothing is checked for it" do
    Given
    lock(
      image_pin("cellbound-3d-linux"),
      pin("UnrealEngine", :gh, group: :game, environments: { "image" => ["cellbound-3d-linux"] }),
    )
    targets = parse_targets(
      "cellbound-3d" => { "platforms" => ["win64"], "environment" => "host", "builder" => "./bin/build", "deps" => ["game"] },
    )

    When
    check.check!(bind(targets))

    Then
    true
  end

  private

  def check
    lockfile = Dev::Deps::LockfileStore.new(dir: @root).read
    Dev::Cli::DepsPlacementCheck.new(group_environments: lockfile.environments_by_group)
  end

  def bind(targets)
    images = Dev::Cli::ProjectImages.new(root: @root)
    Dev::Cli::PlacementBinder.new(images: images, host_os: "linux").bind_targets(targets)
  end

  def parse_targets(targets)
    Dev::Cli::TargetDeclarationParser.new.parse_all(targets)
  end

  def lock(*pins)
    locked = Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new(pins))
    Dev::Deps::LockfileStore.new(dir: @root).write(locked)
  end

  def pin(name, integration, group:, **metadata)
    Dev::Deps::Dependency.new(
      name: name, integration: integration, group: group, version: "1.0", hash: nil, source: "src",
      metadata: metadata.transform_keys(&:to_s),
    )
  end

  def image_pin(name)
    Dev::Deps::Dependency.new(
      name: name, integration: :image, group: :project, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
        "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
        "target_platforms" => ["win64", "linux64"],
      },
    )
  end
end

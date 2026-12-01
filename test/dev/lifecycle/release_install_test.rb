# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/local_store"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# Where a release installs, and binding a build's stage there, over a real
# data root in a temporary directory.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ReleaseInstallTest < Minitest::Test
  REPOSITORY = Dev::Lifecycle::ForgeRepository.new(slug: "JPDuchesne/satisfactory-mod-base")

  def setup
    @root = Pathname(Dir.mktmpdir("release-install-"))
    @stage = @root / "artifacts/satisfactory-mod-base/satisfactory-mod-base-linux64/stage"
    @stage.mkpath
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def install(version = "1.5.0")
    Dev::Lifecycle::ReleaseInstall.new(
      repository: REPOSITORY,
      tag: Dev::Lifecycle::ReleaseTag.new(version),
      store: Dev::Deps::LocalStore.new(data_root: @root.to_s),
    )
  end

  # What `dev up` leaves at a release's path: the tree with the gh marker.
  def install_release(version)
    tree = @root / "gh/JPDuchesne/satisfactory-mod-base/v#{version}"
    tree.mkpath
    (tree / ".dev-gh-release").write("v#{version}")
    tree
  end

  test "the path is the gh integration's tree for the repository and the tag, under the data root" do
    Expect
    install.path == @root / "gh/JPDuchesne/satisfactory-mod-base/v1.5.0"
    install.to_s == (@root / "gh/JPDuchesne/satisfactory-mod-base/v1.5.0").to_s
  end

  test "binding where nothing is links the path to the stage, creating the parents" do
    When
    install.bind!(@stage)

    Then
    install.path.symlink?
    install.path.readlink == @stage
    (install.path / "from-stage.txt").tap { |file| (@stage / "from-stage.txt").write("built") }.read == "built"
  end

  test "binding over an earlier binding replaces it: a link is never a tree" do
    Given "a link a previous build left, pointing elsewhere"
    install.path.dirname.mkpath
    File.symlink((@root / "elsewhere").to_s, install.path.to_s)

    When
    install.bind!(@stage)

    Then
    install.path.readlink == @stage
  end

  test "a version installed on this host is refused: the release is already here, the next build is the next version" do
    Given
    tree = install_release("1.5.0")

    When
    install.bind!(@stage)

    Then
    error = raises Dev::Lifecycle::ReleaseInstall::InstalledHereError
    error.message == "v1.5.0 is installed at #{tree} — a release is never rebuilt; bump VERSION"
    tree.directory? && !tree.symlink?
  end

  test "a directory at the path that dev did not install is refused, naming it" do
    Given "a tree without the marker: a half-extracted install, or a copy someone placed"
    (install.path / "Engine").mkpath

    When
    install.bind!(@stage)

    Then
    error = raises Dev::Lifecycle::ReleaseInstall::OccupiedError
    error.message == "#{install.path} holds a tree dev did not install — move it aside before building here"
    (install.path / "Engine").directory?
  end
end

# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/accessor"
require "dev/deps/lockfile"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "dev/deps/ficsit_integration"
require "dev/deps/xcode_integration"
require "dev/deps/gh_integration"
require "dev/deps/wwise_integration"
require "dev/deps/steam_integration"
require "pathname"
require "tmpdir"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::Deps::AccessorTest < Minitest::Test
  WIN_HASH = "SHA256=#{"a" * 64}".freeze
  LIN_HASH = "SHA256=#{"b" * 64}".freeze

  # Lock an SML dep under the given block (`targets:` as the resolver
  # writes it, or `platforms:` as a lock before dev#837 did) and seed the
  # cache for each of the given SMR targets.
  def setup_locked_sml(dir, metadata: sml_targets, cached: { Dev::Deps::FicsitTarget::Windows => WIN_HASH, Dev::Deps::FicsitTarget::LinuxServer => LIN_HASH })
    dep = Dev::Deps::Dependency.new(name: "SML", integration: :ficsit, group: :app, version: "3.12.0", hash: nil, metadata: metadata)
    lockfile = Dev::Deps::Lockfile.new([dep])

    store = Dev::Deps::LocalStore.new(data_root: dir)
    cached.each do |target, hash|
      key = Dev::Deps::FicsitIntegration.cache_key(name: "SML", version: "3.12.0", target: target, hash: hash)
      artifact = File.join(dir, "#{target}.zip")
      File.binwrite(artifact, "#{target}-bytes")
      File.open(artifact, "rb") { |f| store.put_blob(key, f) }
    end

    [Dev::Deps::Accessor.new(lockfile: lockfile, store: store), store]
  end

  def sml_targets
    {
      "targets" => {
        "SML-win64" => { "hash" => WIN_HASH, "link" => "https://example/win" },
        "SML-server-linux64" => { "hash" => LIN_HASH, "link" => "https://example/lin" },
      },
    }
  end

  def sml_retired_platforms
    {
      "platforms" => {
        "Windows" => { "hash" => WIN_HASH, "link" => "https://example/win" },
        "LinuxServer" => { "hash" => LIN_HASH, "link" => "https://example/lin" },
      },
    }
  end

  def linux_server_key
    Dev::Deps::FicsitIntegration.cache_key(name: "SML", version: "3.12.0", target: Dev::Deps::FicsitTarget::LinuxServer, hash: LIN_HASH)
  end

  # Lock an xcode pin and return an accessor whose install root is inside dir.
  def setup_locked_xcode(dir, version: "26.1.1", installed: true)
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "xcode", integration: :xcode, group: :build,
        version: version, hash: nil, metadata: {},
      ),
    ])
    install_root = File.join(dir, "Applications")
    developer_dir = Dev::Deps::XcodeIntegration.developer_dir(version, root: install_root)
    FileUtils.mkdir_p(developer_dir) if installed

    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      xcode_install_root: install_root,
    )
    [accessor, developer_dir]
  end

  GH_ENGINE_TAG = "5.8.0-mac-editor-1"

  # Lock a gh engine dep; the store places it under the injected data root
  # by identity (gh/<owner>/<repo>/<tag>), optionally published with its marker.
  def setup_locked_gh(dir, installed: true, marker_version: GH_ENGINE_TAG)
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "UnrealEngineMac", integration: :gh, group: :editor,
        version: GH_ENGINE_TAG, hash: nil,
        metadata: { "repo" => "d3mlabs/unreal-engine" },
      ),
    ])
    version_dir = File.join(dir, "gh", "d3mlabs", "unreal-engine", GH_ENGINE_TAG)
    if installed
      FileUtils.mkdir_p(version_dir)
      File.write(File.join(version_dir, Dev::Deps::GhIntegration::MARKER_FILE), marker_version)
    end

    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )
    [accessor, version_dir]
  end

  WWISE_SDK = "2023.1.14.8770"

  # Lock a wwise dep; the store places it under the injected data root by
  # identity (wwise/<sdk>), optionally published with its marker.
  def setup_locked_wwise(dir, installed: true)
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "Wwise", integration: :wwise, group: :build,
        version: WWISE_SDK, hash: nil,
        metadata: { "integration_version" => "2023.1.14.3555", "ue" => "5.6" },
      ),
    ])
    version_dir = File.join(dir, "wwise", WWISE_SDK)
    if installed
      FileUtils.mkdir_p(version_dir)
      File.write(File.join(version_dir, Dev::Deps::WwiseIntegration::MARKER_FILE), WWISE_SDK)
    end

    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )
    [accessor, version_dir]
  end

  test "path wwise returns the locked SDK version's cache dir under the data root" do
    Given "a locked and installed wwise dep"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_wwise(dir)

    When "asking for the wwise path"
    result = accessor.path("wwise", "Wwise")

    Then "it is the version-keyed tree a container mounts as wwise-cli's cache"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path wwise raises NotInstalledError when the version dir is absent" do
    Given "a locked but uninstalled wwise dep"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_wwise(dir, installed: false)

    When "asking for the wwise path"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("wwise", "Wwise")
    end

    Then "the fix is dev up"
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path wwise raises UsageError without a dep name" do
    Given "an accessor"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_wwise(dir)

    When "asking for a wwise path with no name"
    accessor.path("wwise")

    Then
    raises Dev::Deps::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  STEAM_APP = 1690800
  STEAM_BUILD = "15321746"

  # Lock a steam dep; the store places it under the injected data root by
  # identity (steam/<app>), optionally published with its marker.
  def setup_locked_steam(dir, installed: true)
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "SatisfactoryServer", integration: :steam, group: :integration,
        version: STEAM_BUILD, hash: nil,
        metadata: { "app" => STEAM_APP, "branch" => "public" },
      ),
    ])
    version_dir = File.join(dir, "steam", STEAM_APP.to_s, STEAM_BUILD)
    if installed
      FileUtils.mkdir_p(version_dir)
      File.write(File.join(version_dir, Dev::Deps::SteamIntegration::MARKER_FILE), STEAM_BUILD)
    end

    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )
    [accessor, version_dir]
  end

  test "path steam returns the locked build's tree under the data root" do
    Given "a locked and installed steam depot"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_steam(dir)

    When "asking for the server path"
    result = accessor.path("steam", "SatisfactoryServer")

    Then "it is the buildid-keyed tree the integration published, found without the project naming a directory"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path steam raises NotInstalledError when the build dir is absent" do
    Given "a locked but uninstalled steam depot"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_steam(dir, installed: false)

    When "asking for the server path"
    err = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("steam", "SatisfactoryServer")
    end

    Then "the error names the dep and the remedy"
    err.message.include?("SatisfactoryServer")
    err.message.include?("dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  EGS_DIGEST = "SHA256=#{"cd" * 32}".freeze

  # Lock the egs tool; the store places it by identity and digest (egs/<name>/<digest>).
  def setup_locked_egs(dir, installed: true)
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "BuildPatchTool", integration: :egs, group: :default, version: nil, hash: EGS_DIGEST,
        metadata: { "url" => Dev::Deps::BuildPatchTool::DOWNLOAD_URL },
      ),
    ])
    version_dir = File.join(dir, "egs", "BuildPatchTool", EGS_DIGEST)
    if installed
      FileUtils.mkdir_p(version_dir)
      File.write(File.join(version_dir, Dev::Deps::EgsIntegration::MARKER_FILE), EGS_DIGEST)
    end

    accessor = Dev::Deps::Accessor.new(lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir))
    [accessor, version_dir]
  end

  test "path egs returns the locked tool's digest-keyed tree under the data root (dev#426)" do
    Given "a locked and installed BuildPatchTool"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_egs(dir)

    When
    result = accessor.path("egs", "BuildPatchTool")

    Then
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path egs raises NotInstalledError when the tool's tree is absent" do
    Given "a locked but uninstalled BuildPatchTool"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_egs(dir, installed: false)

    When
    err = assert_raises(Dev::Deps::Accessor::NotInstalledError) { accessor.path("egs", "BuildPatchTool") }

    Then
    err.message.include?("BuildPatchTool")
    err.message.include?("dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh returns the locked version dir under the data root" do
    Given "a locked and installed gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_gh(dir)

    When "asking for the engine path"
    result = accessor.path("gh", "UnrealEngineMac")

    Then "it is the version-keyed dir, not a current pointer"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh for a platform-keyed tree answers this platform's tree — each side of a build container its own" do
    Given "a per-platform prebuilt tool locked, installed under this process's platform and under another"
    dir = Dir.mktmpdir("dev-accessor-test-")
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "DepotDownloader", integration: :gh, group: :app,
        version: "DepotDownloader_3.4.0", hash: nil,
        metadata: {
          "repo" => "SteamRE/DepotDownloader",
          "asset_pattern" => "DepotDownloader-{os}-{arch}.zip",
          "asset_os" => { "darwin" => "macos" }, "asset_arch" => { "x86_64" => "x64" },
        },
      ),
    ])
    base = File.join(dir, "gh", "SteamRE", "DepotDownloader")
    other = Dev::Platform.current == "linux-x86_64" ? "darwin-arm64" : "linux-x86_64"
    [Dev::Platform.current, other].each do |platform|
      version_dir = File.join(base, platform, "DepotDownloader_3.4.0")
      FileUtils.mkdir_p(version_dir)
      File.write(File.join(version_dir, Dev::Deps::GhIntegration::MARKER_FILE), "DepotDownloader_3.4.0")
    end
    accessor = Dev::Deps::Accessor.new(lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir))

    When "asking for the tool's path"
    result = accessor.path("gh", "DepotDownloader")

    Then "the tree under this process's platform, never the other's or a platform-less one"
    result == Pathname(File.join(base, Dev::Platform.current, "DepotDownloader_3.4.0"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh raises NotInstalledError when the version dir is absent" do
    Given "a locked but uninstalled gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_gh(dir, installed: false)

    When "asking for the engine path"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("gh", "UnrealEngineMac")
    end

    Then "the fix is dev up"
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh for a tree locked to another host says whose data root holds it, not 'run dev up' (ADR-0008)" do
    Given "a Mac host asking for the linux engine, which only the container's data root holds"
    dir = Dir.mktmpdir("dev-accessor-test-")
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "UnrealEngine", integration: :gh, group: :build,
        version: GH_ENGINE_TAG, hash: nil,
        metadata: { "repo" => "d3mlabs/unreal-engine", "host" => "linux" },
      ),
    ])
    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir), host: "darwin",
    )

    When "asking for the engine path"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("gh", "UnrealEngine")
    end

    Then "the message names the owning host and says to ask from inside, and never suggests dev up here"
    error.message.include?("linux")
    error.message.include?("build host")
    error.message.include?("inside")
    !error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh raises NotInstalledError when the marker records another version" do
    Given "a version dir whose marker was stamped by a different tag (half-published)"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_gh(dir, marker_version: "5.8.0-mac-editor-0")

    When "asking for the engine path"
    accessor.path("gh", "UnrealEngineMac")

    Then
    raises Dev::Deps::Accessor::NotInstalledError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh raises NotLockedError without the dep in the lockfile" do
    Given "a lockfile without any gh dep"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)

    When "asking for an engine path"
    error = assert_raises(Dev::Deps::Accessor::NotLockedError) do
      accessor.path("gh", "UnrealEngineMac")
    end

    Then "the fix is dev deps update"
    error.message.include?("run dev deps update")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path gh raises UsageError without a dep name" do
    Given "an accessor"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_gh(dir)

    When "asking for a gh path with no name"
    accessor.path("gh")

    Then
    raises Dev::Deps::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "print_path gh prints the version dir to the output stream" do
    Given "a locked and installed gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_gh(dir)
    out = StringIO.new

    When "running deps path gh UnrealEngineMac"
    accessor.print_path(["gh", "UnrealEngineMac"], out: out)

    Then
    out.string.strip == version_dir

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path xcode returns the pinned DEVELOPER_DIR" do
    Given "a locked and installed xcode pin"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, developer_dir = setup_locked_xcode(dir)

    When "asking for the xcode path"
    result = accessor.path("xcode")

    Then
    result == Pathname(developer_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path xcode raises NotInstalledError when the pin is not on disk" do
    Given "a locked but uninstalled xcode pin"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_xcode(dir, installed: false)

    When "asking for the xcode path"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("xcode")
    end

    Then "the fix is dev up"
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path xcode raises NotLockedError without an xcode pin in the lockfile" do
    Given "a lockfile without any xcode dep"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)

    When "asking for the xcode path"
    error = assert_raises(Dev::Deps::Accessor::NotLockedError) do
      accessor.path("xcode")
    end

    Then "the fix is dev deps update"
    error.message.include?("run dev deps update")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path ficsit answers a target named in dev's grammar from the pin's targets block (dev#837)" do
    Given "a locked SML with cached client and Linux server zips"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir)

    When "asking for the Linux server's path"
    result = accessor.path("ficsit", "SML", "SML-server-linux64")

    Then "it matches the store's blob path and the file exists"
    result == store.blob_path(linux_server_key)
    File.exist?(result)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path ficsit still answers the operand a script wrote before dev#837 — ficsit.app's spelling — against the targets block" do
    Given "a locked SML in the targets shape"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir)

    When "asking with SMR's name, as snappy's scripts do until they follow"
    result = accessor.path("ficsit", "SML", "LinuxServer")

    Then "the same zip"
    result == store.blob_path(linux_server_key)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path ficsit reads a lock written before dev#837 — a platforms block keyed by ficsit.app's names — under either operand" do
    Given "a locked SML in the retired shape"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir, metadata: sml_retired_platforms)

    Expect "the dev name and SMR's both find the zip"
    accessor.path("ficsit", "SML", "SML-server-linux64") == store.blob_path(linux_server_key)
    accessor.path("ficsit", "SML", "LinuxServer") == store.blob_path(linux_server_key)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "print_path prints the cached path to the output stream" do
    Given "a locked SML with a cached client zip"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)
    out = StringIO.new

    When "running deps path ficsit SML SML-win64"
    accessor.print_path(["ficsit", "SML", "SML-win64"], out: out)

    Then
    out.string.strip.end_with?("Windows-#{"a" * 64}.zip")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises NotLockedError when the dep is not in the lockfile" do
    Given "an empty lockfile"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor = Dev::Deps::Accessor.new(
      lockfile: Dev::Deps::Lockfile::EMPTY,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )

    When "asking for a path"
    accessor.path("ficsit", "SML", "LinuxServer")

    Then
    raises Dev::Deps::Accessor::NotLockedError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises TargetNotLockedError for #{operand.inspect}, naming the locked targets in dev's grammar" do
    Given "a locked SML without a Windows server target"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)

    When "asking for an unlocked target"
    accessor.path("ficsit", "SML", operand)

    Then
    e = raises Dev::Deps::Accessor::TargetNotLockedError
    e.message == "SML has no locked #{operand} target (locked: SML-win64, SML-server-linux64)"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    operand
    "SML-server-win64"
    "WindowsServer"
    "bogus"
  end

  test "path raises NotCachedError when the zip is locked but missing from the cache" do
    Given "a locked Linux server target whose zip was never cached"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir, cached: { Dev::Deps::FicsitTarget::Windows => WIN_HASH })

    When "asking for the uncached path"
    e = assert_raises(Dev::Deps::Accessor::NotCachedError) { accessor.path("ficsit", "SML", "SML-server-linux64") }

    Then "the target is named as dev does, with the install that fetches it: where its platform executes, or for a target that builds for it (dev#839)"
    e.message == "SML (SML-server-linux64) is not cached — dev up downloads it where linux64 executes, " \
      "or for a target that builds for linux64: dev up --target <target>"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "print_path raises UsageError for #{label}" do
    Given "an accessor"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor = Dev::Deps::Accessor.new(
      lockfile: Dev::Deps::Lockfile::EMPTY,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )

    When "printing the path"
    accessor.print_path(args, out: StringIO.new)

    Then
    raises Dev::Deps::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label | args
    "an unknown integration" | ["bogus"]
    "no integration" | []
    "too many arguments" | ["ficsit", "SML", "Windows", "extra"]
  end

  test "#{error} is a #{parent}: the CLI boundary prints it as a clean `dev:` line, never a backtrace" do
    Expect "operand errors are ArgumentErrors, not-yet-provisioned states RuntimeErrors (both exit 1 in Runner#exit_for)"
    error.superclass == parent

    Where
    error | parent
    Dev::Deps::Accessor::UsageError | RuntimeError
    Dev::Deps::Accessor::NotLockedError | ArgumentError
    Dev::Deps::Accessor::TargetNotLockedError | ArgumentError
    Dev::Deps::Accessor::NotCachedError | RuntimeError
    Dev::Deps::Accessor::NotInstalledError | RuntimeError
  end
end

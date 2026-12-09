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

  # The SML pin under the given block (`targets:` as the resolver writes
  # it, or `platforms:` as a lock before dev#837 did).
  def sml_pin(metadata: sml_targets)
    Dev::Deps::Dependency.new(name: "SML", integration: :ficsit, group: :app, version: "3.12.0", hash: nil, metadata: metadata)
  end

  # Lock the given pins (an SML pin by default) and seed the cache for each
  # of the given SMR targets of SML.
  def setup_locked_sml(dir, pins: [sml_pin], cached: { Dev::Deps::FicsitTarget::Windows => WIN_HASH, Dev::Deps::FicsitTarget::LinuxServer => LIN_HASH })
    lockfile = Dev::Deps::Lockfile.new(pins)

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
        "SML-win64" => { "hash" => WIN_HASH },
        "SML-server-linux64" => { "hash" => LIN_HASH },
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

  # A gh pin of a source tree or release: one universal artifact, so one
  # target named by the dependency.
  def gh_pin(name, repo:, metadata: {})
    Dev::Deps::Dependency.new(
      name: name, integration: :gh, group: :editor,
      version: GH_ENGINE_TAG, hash: nil,
      metadata: { "repo" => repo }.merge(metadata),
    )
  end

  # Publish a gh tree under the injected data root by identity
  # (gh/<owner>/<repo>/<tag>), with its marker.
  def publish_gh_tree(dir, repo:, marker_version: GH_ENGINE_TAG)
    version_dir = File.join(dir, "gh", *repo.split("/"), GH_ENGINE_TAG)
    FileUtils.mkdir_p(version_dir)
    File.write(File.join(version_dir, Dev::Deps::GhIntegration::MARKER_FILE), marker_version)
    version_dir
  end

  # Lock a gh engine dep; the store places it under the injected data root
  # by identity (gh/<owner>/<repo>/<tag>), optionally published with its marker.
  def setup_locked_gh(dir, installed: true, marker_version: GH_ENGINE_TAG)
    repo = "d3mlabs/unreal-engine"
    lockfile = Dev::Deps::Lockfile.new([gh_pin("UnrealEngineMac", repo: repo)])
    version_dir = File.join(dir, "gh", repo, GH_ENGINE_TAG)
    publish_gh_tree(dir, repo: repo, marker_version: marker_version) if installed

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

  test "path answers a wwise pin's target — the dependency's name — with the SDK version's cache dir under the data root" do
    Given "a locked and installed wwise dep"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_wwise(dir)

    When "asking for the Wwise target"
    result = accessor.path("Wwise")

    Then "it is the version-keyed tree a container mounts as wwise-cli's cache"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises NotInstalledError when a wwise pin's version dir is absent" do
    Given "a locked but uninstalled wwise dep"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_wwise(dir, installed: false)

    When "asking for the Wwise target"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("Wwise")
    end

    Then "the fix is dev up"
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  STEAM_APP = 1690800
  STEAM_BUILD = "15321746"

  # Lock a steam dep under the given metadata; the store places it under
  # the injected data root by identity (steam/<app>), optionally published
  # with its marker.
  def setup_locked_steam(dir, installed: true, metadata: { "app" => STEAM_APP, "branch" => "public" })
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "SatisfactoryServer", integration: :steam, group: :integration,
        version: STEAM_BUILD, hash: nil, metadata: metadata,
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

  test "path answers a steam pin written before dev#837 — no targets block — by the dependency's name" do
    Given "a locked and installed steam depot, its pin carrying no targets block"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_steam(dir)

    When "asking for the server by its dependency's name"
    result = accessor.path("SatisfactoryServer")

    Then "it is the buildid-keyed tree the integration published, found without the project naming a directory"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path answers a steam pin's one locked target under #{operand.inspect}: fully named, or by the partial name that leaves one (dev#838)" do
    Given "a locked and installed steam depot whose targets block names SatisfactoryServer-linux64"
    dir = Dir.mktmpdir("dev-accessor-test-")
    metadata = { "app" => STEAM_APP, "branch" => "public", "targets" => { "SatisfactoryServer-linux64" => {} } }
    accessor, version_dir = setup_locked_steam(dir, metadata: metadata)

    When "asking for the target"
    result = accessor.path(operand)

    Then "the one tree"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    operand
    "SatisfactoryServer-linux64"
    "SatisfactoryServer"
  end

  test "path raises NotInstalledError when a steam pin's build dir is absent" do
    Given "a locked but uninstalled steam depot"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_steam(dir, installed: false)

    When "asking for the server target"
    err = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("SatisfactoryServer")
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

  test "path answers an egs pin's target with the locked tool's digest-keyed tree under the data root (dev#426)" do
    Given "a locked and installed BuildPatchTool"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_egs(dir)

    When
    result = accessor.path("BuildPatchTool")

    Then
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises NotInstalledError when an egs tool's tree is absent" do
    Given "a locked but uninstalled BuildPatchTool"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_egs(dir, installed: false)

    When
    err = assert_raises(Dev::Deps::Accessor::NotInstalledError) { accessor.path("BuildPatchTool") }

    Then
    err.message.include?("BuildPatchTool")
    err.message.include?("dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path answers a gh pin's target — the dependency's name — with the locked version dir under the data root" do
    Given "a locked and installed gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_gh(dir)

    When "asking for the engine"
    result = accessor.path("UnrealEngineMac")

    Then "it is the version-keyed dir, not a current pointer"
    result == Pathname(version_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path for a platform-keyed gh tree answers this platform's tree — each side of a build container its own" do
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

    When "asking for the tool"
    result = accessor.path("DepotDownloader")

    Then "the tree under this process's platform, never the other's or a platform-less one"
    result == Pathname(File.join(base, Dev::Platform.current, "DepotDownloader_3.4.0"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises NotInstalledError when a gh pin's version dir is absent" do
    Given "a locked but uninstalled gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_gh(dir, installed: false)

    When "asking for the engine"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("UnrealEngineMac")
    end

    Then "the fix is dev up"
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path for a tree held in other environments names them and this one, not 'run dev up' (dev#879)" do
    Given "a Mac host asking for SML's source tree, which the mod base's image alone holds"
    dir = Dir.mktmpdir("dev-accessor-test-")
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "SML", integration: :gh, group: :build, version: "v3.12.1", hash: nil,
        metadata: { "repo" => "satisfactorymodding/SatisfactoryModLoader", "environments" => { "image" => ["satisfactory-mod-base-linux"] } },
      ),
    ])
    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir), host: "darwin",
      environment: Dev::Deps::Environment::Host.new(os: :darwin),
    )

    When "asking for the tree"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) { accessor.path("SML") }

    Then "the message names the holding environment's data root and this environment, and says to ask from inside"
    error.message == "SML@v3.12.1 lives in `image \"satisfactory-mod-base-linux\"`'s data root, not `host :darwin`'s — " \
      "ask for it from inside: a command placed there"
    !error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path for a tree held in this environment and not installed says run dev up (dev#879)" do
    Given "the container of the image that holds the tree, before its install"
    dir = Dir.mktmpdir("dev-accessor-test-")
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(
        name: "SML", integration: :gh, group: :build, version: "v3.12.1", hash: nil,
        metadata: { "repo" => "satisfactorymodding/SatisfactoryModLoader", "environments" => { "image" => ["satisfactory-mod-base-linux"] } },
      ),
    ])
    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir), host: "linux",
      environment: Dev::Deps::Environment::Image.new(name: "satisfactory-mod-base-linux"),
    )

    When
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) { accessor.path("SML") }

    Then
    error.message.include?("SML@v3.12.1 is not installed at")
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path for a ficsit zip of a pin held in other environments names them before the install that fetches it (dev#879)" do
    Given "SML's zips held in the Linux image, asked for on a Mac host with nothing cached"
    dir = Dir.mktmpdir("dev-accessor-test-")
    pin = sml_pin(metadata: sml_targets.merge("environments" => { "image" => ["snappy-linux"] }))
    lockfile = Dev::Deps::Lockfile.new([pin])
    accessor = Dev::Deps::Accessor.new(
      lockfile: lockfile, store: Dev::Deps::LocalStore.new(data_root: dir), host: "darwin",
      environment: Dev::Deps::Environment::Host.new(os: :darwin),
    )

    When
    e = assert_raises(Dev::Deps::Accessor::NotCachedError) { accessor.path("SML-server-linux64") }

    Then
    e.message == "SML (SML-server-linux64) is not cached — SML@3.12.0 lives in `image \"snappy-linux\"`'s data root, not `host :darwin`'s — " \
      "ask for it from inside: a command placed there"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path for a tree locked to another host says whose data root holds it, not 'run dev up' (ADR-0008)" do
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

    When "asking for the engine"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("UnrealEngine")
    end

    Then "the message names the owning host and says to ask from inside, and never suggests dev up here"
    error.message.include?("linux")
    error.message.include?("build host")
    error.message.include?("inside")
    !error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises NotInstalledError when a gh tree's marker records another version" do
    Given "a version dir whose marker was stamped by a different tag (half-published)"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_gh(dir, marker_version: "5.8.0-mac-editor-0")

    When "asking for the engine"
    accessor.path("UnrealEngineMac")

    Then
    raises Dev::Deps::Accessor::NotInstalledError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises TargetNotLockedError for a name no pin publishes, listing the lock's targets" do
    Given "a lock pinning SML and nothing named UnrealEngineMac"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)

    When "asking for the engine"
    error = assert_raises(Dev::Deps::Accessor::TargetNotLockedError) do
      accessor.path("UnrealEngineMac")
    end

    Then "the refusal lists what is locked and the fix is dev deps update"
    error.message == "'UnrealEngineMac' names no locked target (locked: SML-win64, SML-server-linux64) — run dev deps update"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path answers the xcode pin's target with the pinned DEVELOPER_DIR" do
    Given "a locked and installed xcode pin"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, developer_dir = setup_locked_xcode(dir)

    When "asking for xcode"
    result = accessor.path("xcode")

    Then
    result == Pathname(developer_dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path raises NotInstalledError when the xcode pin is not on disk" do
    Given "a locked but uninstalled xcode pin"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_xcode(dir, installed: false)

    When "asking for xcode"
    error = assert_raises(Dev::Deps::Accessor::NotInstalledError) do
      accessor.path("xcode")
    end

    Then "the fix is dev up"
    error.message.include?("run dev up")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path answers a ficsit target named in dev's grammar from the pin's targets block (dev#837)" do
    Given "a locked SML with cached client and Linux server zips"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir)

    When "asking for the Linux server"
    result = accessor.path("SML-server-linux64")

    Then "it matches the store's blob path and the file exists"
    result == store.blob_path(linux_server_key)
    File.exist?(result)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path reads a ficsit pin written before dev#837 — a platforms block keyed by ficsit.app's names — under the target's dev name" do
    Given "a locked SML in the retired shape"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir, pins: [sml_pin(metadata: sml_retired_platforms)])

    Expect "the dev name finds the zip"
    accessor.path("SML-server-linux64") == store.blob_path(linux_server_key)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path answers a partial name that leaves one target: SML-server over one locked server" do
    Given "a locked SML with one server target"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir)

    When "asking for the server, platform left open"
    result = accessor.path("SML-server")

    Then "the one server's zip"
    result == store.blob_path(linux_server_key)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path refuses a name admitting several targets with the one-value rule, naming them: #{operand}" do
    Given "a locked SML with three targets"
    dir = Dir.mktmpdir("dev-accessor-test-")
    targets = sml_targets
    targets["targets"]["SML-server-win64"] = { "hash" => "SHA256=#{"c" * 64}" }
    accessor, = setup_locked_sml(dir, pins: [sml_pin(metadata: targets)])

    When "asking by a partial name"
    accessor.path(operand)

    Then "the refusal is the one dev build gives: the admitted targets, name one"
    e = raises Dev::Deps::Accessor::AmbiguousTargetError
    e.message == "'#{operand}' admits #{admitted.size} targets: #{admitted.join(", ")} — name one"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    operand      | admitted
    "SML"        | ["SML-win64", "SML-server-linux64", "SML-server-win64"]
    "SML-server" | ["SML-server-linux64", "SML-server-win64"]
  end

  test "path raises TargetNotLockedError for #{operand.inspect}, naming the locked targets in dev's grammar" do
    Given "a locked SML without a Windows server target"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)

    When "asking for an unlocked target"
    accessor.path(operand)

    Then
    e = raises Dev::Deps::Accessor::TargetNotLockedError
    e.message == "'#{operand}' names no locked target (locked: SML-win64, SML-server-linux64) — run dev deps update"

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

    When "asking for the uncached target"
    e = assert_raises(Dev::Deps::Accessor::NotCachedError) { accessor.path("SML-server-linux64") }

    Then "the target is named as dev does, with the install that fetches it: where its platform executes, or for a target that builds for it (dev#839)"
    e.message == "SML (SML-server-linux64) is not cached — dev up downloads it where linux64 executes, " \
      "or for a target that builds for linux64: dev up --target <target>"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # --- two pins of one name: snappy's gh SML (the source tree) beside its ficsit SML (the zips) ---

  test "path resolves a target across pins sharing a name without a qualifier when only one publishes it" do
    Given "a gh SML source tree and a ficsit SML both locked"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir, pins: [gh_pin("SML", repo: "satisfactorymodding/SatisfactoryModLoader"), sml_pin])

    When "asking for the Linux server zip, which only the ficsit pin publishes"
    result = accessor.path("SML-server-linux64")

    Then "the ficsit zip, no qualifier needed"
    result == store.blob_path(linux_server_key)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path refuses the bare dependency name over two pins, listing each admitted target with its integration" do
    Given "a gh SML source tree and a ficsit SML both locked"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir, pins: [gh_pin("SML", repo: "satisfactorymodding/SatisfactoryModLoader"), sml_pin])

    When "asking for SML"
    accessor.path("SML")

    Then "the gh pin's one target and the ficsit pin's two, each qualified so the next operand is readable off the message"
    e = raises Dev::Deps::Accessor::AmbiguousTargetError
    e.message == "'SML' admits 3 targets: gh SML, ficsit SML-win64, ficsit SML-server-linux64 — name one"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path qualified by the integration picks that pin's target among a name two pins publish" do
    Given "a gh SML whose release publishes an SML-win64 target beside the ficsit SML's zips"
    dir = Dir.mktmpdir("dev-accessor-test-")
    repo = "satisfactorymodding/SatisfactoryModLoader"
    release = gh_pin("SML", repo: repo, metadata: { "targets" => { "SML-win64" => {} } })
    accessor, store = setup_locked_sml(dir, pins: [release, sml_pin])
    tree = publish_gh_tree(dir, repo: repo)

    When "asking for SML-win64 bare, then qualified each way"
    bare = assert_raises(Dev::Deps::Accessor::AmbiguousTargetError) { accessor.path("SML-win64") }

    Then "the bare form is refused naming both; each qualifier answers its pin's artifact"
    bare.message == "'SML-win64' admits 2 targets: gh SML-win64, ficsit SML-win64 — name one"
    accessor.path("SML-win64", integration: :gh) == Pathname(tree)
    accessor.path("SML-win64", integration: :ficsit) ==
      store.blob_path(Dev::Deps::FicsitIntegration.cache_key(name: "SML", version: "3.12.0", target: Dev::Deps::FicsitTarget::Windows, hash: WIN_HASH))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "path qualified by an integration lists only that integration's targets when the name is not among them" do
    Given "a gh SML source tree and a ficsit SML both locked"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir, pins: [gh_pin("SML", repo: "satisfactorymodding/SatisfactoryModLoader"), sml_pin])

    When "asking gh for the Linux server zip"
    accessor.path("SML-server-linux64", integration: :gh)

    Then
    e = raises Dev::Deps::Accessor::TargetNotLockedError
    e.message == "'SML-server-linux64' names no locked target (locked: SML) — run dev deps update"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # --- print_path: the three argv shapes ---

  test "print_path prints the target's path to the output stream and nothing to err" do
    Given "a locked and installed gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_gh(dir)
    out = StringIO.new
    err = StringIO.new

    When "running deps path UnrealEngineMac"
    accessor.print_path(["UnrealEngineMac"], out: out, err: err)

    Then
    out.string == "#{version_dir}\n"
    err.string.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "print_path with an integration and a target is the qualified form, printed with no note: the old `gh <name>` reads as it" do
    Given "a locked and installed gh engine"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, version_dir = setup_locked_gh(dir)
    out = StringIO.new
    err = StringIO.new

    When "running deps path gh UnrealEngineMac"
    accessor.print_path(["gh", "UnrealEngineMac"], out: out, err: err)

    Then
    out.string == "#{version_dir}\n"
    err.string.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "print_path keeps `ficsit <mod> <target>` one release as an alias — #{operand} — printing the path alone on out and the replacement on err" do
    Given "a locked SML with a cached Linux server zip"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, store = setup_locked_sml(dir)
    out = StringIO.new
    err = StringIO.new

    When "running the alias as snappy's scripts did before dev#845"
    accessor.print_path(["ficsit", "SML", operand], out: out, err: err)

    Then "out is the path a `$(…)` captures, err names the target form and the drop"
    out.string == "#{store.blob_path(linux_server_key)}\n"
    err.string == "deprecated: `dev deps path ficsit SML #{operand}` — a target is named on its own: " \
      "`dev deps path SML-server-linux64`; the alias goes with the next release\n"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    operand
    "SML-server-linux64"
    "LinuxServer"
  end

  test "print_path's alias raises NotLockedError when the mod is not in the lockfile" do
    Given "an empty lockfile"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor = Dev::Deps::Accessor.new(
      lockfile: Dev::Deps::Lockfile::EMPTY,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )

    When "running the alias"
    accessor.print_path(["ficsit", "SML", "LinuxServer"], out: StringIO.new, err: StringIO.new)

    Then
    e = raises Dev::Deps::Accessor::NotLockedError
    e.message.include?("run dev deps update")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "print_path's alias raises TargetNotLockedError for a target the mod does not lock, in either spelling" do
    Given "a locked SML without a Windows server target"
    dir = Dir.mktmpdir("dev-accessor-test-")
    accessor, = setup_locked_sml(dir)

    When "running the alias for the Windows server"
    accessor.print_path(["ficsit", "SML", "WindowsServer"], out: StringIO.new, err: StringIO.new)

    Then
    e = raises Dev::Deps::Accessor::TargetNotLockedError
    e.message == "SML has no locked WindowsServer target (locked: SML-win64, SML-server-linux64)"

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
    accessor.print_path(args, out: StringIO.new, err: StringIO.new)

    Then
    raises Dev::Deps::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label | args
    "no operand" | []
    "a qualifier naming no integration deps path answers" | ["bogus", "SML-win64"]
    "three operands not of the ficsit alias" | ["gh", "SML", "SML-win64"]
    "too many operands" | ["ficsit", "SML", "Windows", "extra"]
  end

  test "#{error} is a #{parent}: the CLI boundary prints it as a clean `dev:` line, never a backtrace" do
    Expect "operand errors are ArgumentErrors, not-yet-provisioned states RuntimeErrors (both exit 1 in Runner#exit_for)"
    error.superclass == parent

    Where
    error | parent
    Dev::Deps::Accessor::UsageError | RuntimeError
    Dev::Deps::Accessor::NotLockedError | ArgumentError
    Dev::Deps::Accessor::TargetNotLockedError | ArgumentError
    Dev::Deps::Accessor::AmbiguousTargetError | ArgumentError
    Dev::Deps::Accessor::NotCachedError | RuntimeError
    Dev::Deps::Accessor::NotInstalledError | RuntimeError
  end
end

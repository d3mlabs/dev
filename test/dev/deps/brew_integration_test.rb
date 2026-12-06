# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/brew_integration"
require "dev/deps/brew_repository"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "dev/deps/tap"
require "dev/host_lock"
require "support/recording_ui"
require "fileutils"
require "etc"
require "pathname"
require "tmpdir"
require "uri"

# A HostLock that answers whether it is currently held.
class HoldingLock < Dev::HostLock
  def initialize(name:, root:)
    super
    @holding = false
  end

  def holding?
    @holding
  end

  def synchronize
    super do
      @holding = true
      yield
    ensure
      @holding = false
    end
  end
end

transform!(RSpock::AST::Transformation)
class Dev::Deps::BrewIntegrationTest < Minitest::Test
  include SorbetHelper

  # An integration built without a lock defaults to the data root's; the
  # tests' data root is a tmpdir, never this machine's.
  def setup
    super
    @data_root = Dir.mktmpdir("dev-brew-int-root-")
    @original_data_root = ENV["DEV_DATA_ROOT"]
    ENV["DEV_DATA_ROOT"] = @data_root
  end

  def teardown
    ENV["DEV_DATA_ROOT"] = @original_data_root
    FileUtils.rm_rf(@data_root)
    super
  end

  # The argv prefix every brew write carries: brew's download cache in the
  # store rooted at `dir`.
  #
  # @param dir [String] the test's data root
  # @return [Array<String>]
  def cache_env(dir)
    ["env", cache_assignment(dir)]
  end

  # The one assignment an escalated write hands to sudo itself: sudo
  # matches the command, so `env` cannot stand in front of brew there.
  #
  # @param dir [String] the data root
  # @return [String]
  def cache_assignment(dir)
    "HOMEBREW_CACHE=#{dir}/tool-caches/brew"
  end

  # The executable an escalated write names: the rule the agent host
  # bootstrap grants is a path, and the agent's PATH is nobody's promise.
  #
  # @param prefix [String] the brew prefix
  # @return [String]
  def owner_brew(prefix)
    File.join(prefix, "bin", "brew")
  end

  # The one read of the Cellar a batch pays: `brew list --versions` for
  # its formulae, before any write and again after one.
  #
  # @param names [Array<String>] formula names (`llvm@18`, not `llvm`)
  # @return [Array<String>]
  def list_argv(*names)
    ["brew", "list", "--versions", "--formula", *names]
  end

  # What `brew list --versions` answers: one `name version…` line per keg
  # brew has, exit 1 when any name asked is missing (an empty listing
  # always is).
  #
  # @param lines [Array<String>]
  # @param missing [Boolean] whether a name asked for is not listed
  # @return [Array(String, String, Process::Status)]
  def listing(*lines, missing: lines.empty?)
    [lines.map { |line| "#{line}\n" }.join, "", exit_status(missing ? 1 : 0)]
  end

  # A brew write that succeeded.
  #
  # @return [Array(String, String, Process::Status)]
  def brew_ok
    ["", "", exit_status(0)]
  end

  # A brew write that failed, in brew's (or sudo's) words.
  #
  # @param stderr [String]
  # @return [Array(String, String, Process::Status)]
  def brew_failed(stderr)
    ["", stderr, exit_status(1)]
  end

  test "install_all calls brew install for each formula dep" do
    Given "a brew dependency"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    repository = Dev::Deps::BrewRepository.new
    integration = Dev::Deps::BrewIntegration.new(ui: RecordingUi.new, repository: repository, store: store, brew_prefix: dir)
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "3.31.4", hash: "SHA256=abc", metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the Cellar is read before and under the lock, brew installs the formula, and the Cellar is read again to verify it"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 3.31.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all installs the bare formula for an unversioned dep" do
    Given "an unversioned brew dependency (resolved version recorded, no suffix)"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    integration = Dev::Deps::BrewIntegration.new(ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: store, brew_prefix: dir)
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.3.4", hash: "SHA256=abc", metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "brew install targets the bare formula, never name@resolved-version"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.3.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all installs the versioned formula from the suffix metadata" do
    Given "a versioned brew dependency (resolved 18.1.8, suffix 18)"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    integration = Dev::Deps::BrewIntegration.new(ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: store, brew_prefix: dir)
    deps = [
      Dev::Deps::Dependency.new(name: "llvm", integration: :brew, group: :build,
        version: "18.1.8", hash: "SHA256=abc",
        metadata: { "version_suffix" => "18" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "brew install targets llvm@18, not llvm@18.1.8"
    1 * Open3.capture3(*list_argv("llvm@18")) >> listing("llvm@18 18.1.8")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("llvm@18")) >> listing
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "llvm@18") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises InstallError when brew install fails" do
    Given "a brew dependency with a failing install"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    repository = Dev::Deps::BrewRepository.new
    integration = Dev::Deps::BrewIntegration.new(ui: RecordingUi.new, repository: repository, store: store, brew_prefix: dir)
    deps = [
      Dev::Deps::Dependency.new(name: "bad_formula", integration: :brew, group: :build,
        version: "1.0.0", hash: nil, metadata: { "version_suffix" => "1" }),
    ]

    When "installing all"
    error = assert_raises(Dev::Deps::Integration::PartialInstallError) do
      integration.install_all(deps)
    end

    Then "the per-dep failure is the brew install error"
    _ * Open3.capture3(*list_argv("bad_formula@1")) >> listing
    _ * Open3.capture3(*cache_env(dir), "brew", "install", "bad_formula@1") >> brew_failed("Error: No available formula")
    error.failures[0][1].is_a?(Dev::Deps::BrewIntegration::InstallError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all attempts the remaining formulae when one fails, then raises the aggregate" do
    Given "two brew dependencies, the first of which fails to install"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    integration = Dev::Deps::BrewIntegration.new(ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: store, brew_prefix: dir)
    deps = [
      Dev::Deps::Dependency.new(name: "bad_formula", integration: :brew, group: :build,
        version: "1.0.0", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "good_formula", integration: :brew, group: :build,
        version: "2.0.0", hash: nil, metadata: {}),
    ]

    When "installing all and capturing the aggregate error"
    error = nil
    begin
      integration.install_all(deps)
    rescue StandardError => e
      error = e
    end

    Then "good_formula was still installed (Mocha-verified) and the aggregate lists bad_formula"
    1 * Open3.capture3(*list_argv("bad_formula", "good_formula")) >> listing("good_formula 2.0.0", missing: true)
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    4 * Open3.capture3(*list_argv("bad_formula", "good_formula")) >> listing
    _ * Open3.capture3(*cache_env(dir), "brew", "install", "bad_formula") >> brew_failed("Error: No available formula")
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "good_formula") >> brew_ok
    error.is_a?(Dev::Deps::Integration::PartialInstallError)
    error.failures.map(&:first) == ["bad_formula"]
    error.failures[0][1].is_a?(Dev::Deps::BrewIntegration::InstallError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # --- Reading the Cellar: one brew call per batch, not per keg (dev#375) -----

  test "install_all reads the Cellar once for the batch: one brew list --versions for the formulae, one for the casks, nothing per keg" do
    Given "two locked formulae and a cask, all installed"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "3.31.4", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "llvm", integration: :brew, group: :build, version: "18.1.8", hash: nil,
        metadata: { "version_suffix" => "18" }),
      Dev::Deps::Dependency.new(name: "blender", integration: :cask, group: :asset, version: "5.1", hash: nil,
        metadata: { "cask" => true }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "brew is asked once about the formulae and once about the casks; every keg reads from that, and nothing is installed"
    0 * Open3.capture3(any_parameters)
    0 * integration.system(any_parameters)
    1 * Open3.capture3("brew", "list", "--versions", "--formula", "cmake", "llvm@18") >>
      ["cmake 3.31.4\nllvm@18 18.1.8_1\n", "", exit_status(0)]
    1 * Open3.capture3("brew", "list", "--versions", "--cask", "blender") >> ["blender 5.1.2\n", "", exit_status(0)]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ai-flow#116 / dev#483: a keg found missing is converged under the
  # host-wide brew lock (Dev::HostLock), and the Cellar is asked again once
  # the lock is held — the other slot that held it may have installed the
  # very same keg. Brew's own per-formula lock would have failed us instead.
  test "a formula found missing is re-checked under the host lock: one another holder installed meanwhile is not installed again" do
    Given "cmake absent on the first look, present once the lock is ours"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      lock: Dev::HostLock.new(name: "brew", root: dir),
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "3.31.4", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "nothing is written, and the lockfile is the data root's"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 3.31.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing
    0 * Open3.capture3(*cache_env(dir), "brew", "install", "cmake")
    File.exist?(File.join(dir, "locks", "brew.lock"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "every brew write runs holding the host lock" do
    Given "cmake absent, and a lock that records whether it is held"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    lock = HoldingLock.new(name: "brew", root: dir)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      lock: lock,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "3.31.4", hash: nil, metadata: {}),
    ]
    held_during_install = nil
    # call order: the install spawn must fall between the lock's acquire and release, which only a predicate reading the lock at the spawn can state
    Open3.stubs(:capture3).with do |*argv|
      next false unless argv.include?("install")

      held_during_install = lock.holding?
      true
    end.returns(["", "", exit_status(0)])

    When "installing all"
    integration.install_all(deps)

    Then "the install ran inside the hold, and the hold is over"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 3.31.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    held_during_install == true
    lock.holding? == false

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a formula the listing lacks is installed, and the Cellar is re-read after the write; brew's exit 1 for a missing name is no error" do
    Given "cmake absent and llvm@18 installed, which brew lists with exit status 1"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "3.31.4", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "llvm", integration: :brew, group: :build, version: "18.1.8", hash: nil,
        metadata: { "version_suffix" => "18" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "only cmake is installed — the listing is re-read under the host lock before the write — and its verification reads the re-listed Cellar"
    1 * Open3.capture3(*list_argv("cmake", "llvm@18")) >> listing("cmake 3.31.4", "llvm@18 18.1.8")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake", "llvm@18")) >> listing("llvm@18 18.1.8", missing: true)
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_ok
    0 * Open3.capture3(*cache_env(dir), "brew", "install", "llvm@18")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a Cellar that lists nothing (brew absent) leaves every formula to its install, which then fails in brew's own words" do
    Given "no brew on PATH"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
    )
    dep = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "3.31.4", hash: nil, metadata: {})

    When "installing all"
    integration.install_all([dep])

    Then "the per-dep failure is the install's"
    _ * Open3.capture3(*list_argv("cmake")) >> raises(Errno::ENOENT, "brew")
    _ * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_failed("brew: not found\n")
    error = raises Dev::Deps::Integration::PartialInstallError
    error.failures.fetch(0).fetch(1).is_a?(Dev::Deps::BrewIntegration::InstallError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # --- B: verify the installed version against the lock -----------------------

  test "install_formula verifies the installed version against the lock: #{description}" do
    Given "a locked formula and what brew reports installed after the install step"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
    )
    dep = Dev::Deps::Dependency.new(name: "llvm", integration: :brew, group: :build,
      version: "18.1.8", hash: nil, metadata: { "version_suffix" => "18" })
    converges = passes ? 0 : 1

    When "installing"
    outcome = begin
      integration.install_all([dep])
      :ok
    rescue Dev::Deps::Integration::PartialInstallError => e
      e.failures.fetch(0).fetch(1)
    end

    Then "a keg at the locked version (revision suffix aside) passes; anything else is a typed mismatch naming both"
    _ * Open3.capture3(*list_argv("llvm@18")) >> [brew_list, "", exit_status(0)]
    converges * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    converges * Open3.capture3(*cache_env(dir), "brew", "upgrade", "llvm@18") >> brew_ok
    passes ? outcome == :ok : outcome.is_a?(Dev::Deps::BrewIntegration::VersionMismatchError)
    passes || outcome.message.include?("llvm@18 18.1.9")
    passes || outcome.message.include?("18.1.8")
    passes || outcome.message.include?("dev deps update")
    passes || !outcome.message.include?("brew upgrade")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    description                        | brew_list                      | passes
    "exact match"                      | "llvm@18 18.1.8\n"             | true
    "match behind a brew revision"     | "llvm@18 18.1.8_1\n"           | true
    "one of several kegs matches"      | "llvm@18 18.1.7 18.1.8\n"      | true
    "brew moved on past the lock"      | "llvm@18 18.1.9\n"             | false
  end

  test "install_formula verifies after a fresh install too, so a lock brew can no longer satisfy fails at once" do
    Given "a formula not yet installed, whose install lands a newer version than the lock pins"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
    )
    dep = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
      version: "4.4.3", hash: nil, metadata: {})

    When "installing"
    integration.install_all([dep])

    Then "the mismatch is the per-dep failure"
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.5.0")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_ok
    1 * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    1 * Open3.capture3(*cache_env(dir), "brew", "upgrade", "cmake") >> brew_ok
    error = raises Dev::Deps::Integration::PartialInstallError
    error.failures.fetch(0).fetch(1).is_a?(Dev::Deps::BrewIntegration::VersionMismatchError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # --- Converging a keg at another version to the lock (dev#350, dev#356) ----

  COMMIT = "3c67e3be0b6a8c7e2d5e2f5d3f8b1f2a5a4b0c0d"

  # A cmake pin at `locked`, from `tap` at COMMIT (homebrew/core when nil).
  #
  # @param locked [String]
  # @param tap [String, nil]
  # @return [Dev::Deps::Dependency]
  def cmake_pin(locked, tap: nil)
    metadata = { "format" => "bottle", "tap_commit" => COMMIT }
    metadata["tap"] = tap if tap
    Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: locked, hash: nil, metadata:)
  end

  # A pin written before the lock recorded tap commits.
  #
  # @param locked [String]
  # @return [Dev::Deps::Dependency]
  def legacy_cmake_pin(locked)
    Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: locked, hash: nil, metadata: {})
  end

  # An integration over a fake pinner. The install path is a formula spec
  # from a pinned tap, never a bottle on disk (Homebrew installs none,
  # dev#356): every test over it states each brew spawn's exact argv as an
  # interaction, so a spawn naming a tarball is an unexpected invocation.
  #
  # @param dir [String] the data root
  # @param pinner [Mocha::Mock]
  # @return [Dev::Deps::BrewIntegration]
  def converging_integration(dir, pinner, ui: RecordingUi.new)
    Dev::Deps::BrewIntegration.new(
      repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      tap_pinner: pinner, ui: ui,
    )
  end

  test "a keg at another version is converged through its tap at the lock's commit: #{description}" do
    Given "cmake 4.4.4 installed, the lock pinning 4.4.5 from a tap commit"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    ui = RecordingUi.new
    integration = converging_integration(dir, pinner, ui: ui)

    When "installing"
    integration.install_all([cmake_pin("4.4.5", tap:)])

    Then "brew is brought current, the tap is pinned, brew installs the spec from it and not from the API, the tap is restored; nothing is downloaded by dev; the converge is a fact and the update and install are spins (brew is ours)"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4 4.4.5")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    1 * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    1 * pinner.pin!(pinned_tap, COMMIT)
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", spec) >> brew_ok
    1 * pinner.restore!(pinned_tap)
    0 * Open3.capture3("curl", any_parameters)
    ui.rows == [
      [:note, "cmake is 4.4.4 here — converging to the locked 4.4.5", 0],
      [:spin, "Updating brew", 0],
      [:spin, "Installing #{spec} 4.4.5 from #{pinned_tap} at #{COMMIT[0, 12]}", 0],
    ]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    description      | tap                | pinned_tap         | spec
    "a core formula" | nil                | "homebrew/core"    | "cmake"
    "a tap formula"  | "d3mlabs/d3mlabs"  | "d3mlabs/d3mlabs"  | "d3mlabs/d3mlabs/cmake"
  end

  test "brew is updated once for a batch, before its first pinned install: a formula at the lock's commit is read by the brew of its day" do
    Given "two formulae behind the lock, each pinned to a tap commit"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = converging_integration(dir, pinner)
    ninja = Dev::Deps::Dependency.new(name: "ninja", integration: :brew, group: :build, version: "1.13.2", hash: nil,
      metadata: { "format" => "bottle", "tap_commit" => COMMIT })

    When "installing"
    capture_io { integration.install_all([cmake_pin("4.5.1"), ninja]) }

    Then "one brew update precedes the two pinned installs"
    1 * Open3.capture3(*list_argv("cmake", "ninja")) >> listing("cmake 4.5.1", "ninja 1.13.2")
    1 * Open3.capture3(*list_argv("cmake", "ninja")) >> listing("cmake 4.5.1", "ninja 1.13.1")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake", "ninja")) >> listing("cmake 4.4.4", "ninja 1.13.1")
    1 * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    _ * pinner.pin!
    _ * pinner.restore!
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "cmake") >> brew_ok
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "ninja") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an offline brew update before a pinned install is a warning; the install runs with the brew this machine has" do
    Given "an offline brew update and a formula behind the lock"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    ui = RecordingUi.new
    integration = converging_integration(dir, pinner, ui: ui)

    When "installing"
    integration.install_all([cmake_pin("4.4.5")])

    Then "the update closed as the failure it was, the warning follows with brew's words, and the pinned install is its own spin"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4 4.4.5")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    _ * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_failed("fatal: unable to access\n")
    _ * pinner.pin!
    _ * pinner.restore!
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "cmake") >> brew_ok
    ui.rows == [
      [:note, "cmake is 4.4.4 here — converging to the locked 4.4.5", 0],
      [:spin, "Updating brew", 0],
      [:note, "{{x}} brew update failed (fatal: unable to access) — installing with the brew this machine has", 0],
      [:spin, "Installing cmake 4.4.5 from homebrew/core at #{COMMIT[0, 12]}", 0],
    ]
    ui.out_text.lines.map(&:chomp).include?("✗ Updating brew")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a locked version older than the linked keg: brew's refusal is answered with --force --skip-link" do
    Given "cmake 4.4.6 installed and linked, the lock pinning 4.4.5, and brew refusing the plain install"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = converging_integration(dir, pinner)
    refusal = "Error: cmake 4.4.6 is already installed\nTo install 4.4.5, first run:\n  brew unlink cmake\n"

    When "installing"
    capture_io { integration.install_all([cmake_pin("4.4.5")]) }

    Then "the second install skips brew's link and keg-only checks — the project activates the keg by path, the link stays the user's"
    _ * pinner.pin!
    _ * pinner.restore!
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.5 4.4.6")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.6")
    _ * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    _ * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "cmake") >> brew_failed(refusal)
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "--force", "--skip-link", "cmake") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the tap is restored when brew refuses both installs, and the failure is the mismatch with brew's words" do
    Given "a pinned formula today's brew will not read (an old commit's DSL)"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = converging_integration(dir, pinner)
    dsl = "Error: homebrew/core/cmake: 'because' argument should use valid symbol or a string!\n"

    When "installing"
    capture_io { integration.install_all([cmake_pin("4.4.5")]) }

    Then "restored regardless; the mismatch names what brew has, what the lock pins, brew's reason, and the re-lock"
    _ * pinner.pin!
    1 * pinner.restore!("homebrew/core")
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.6")
    _ * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    _ * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "cmake") >> brew_failed(dsl)
    _ * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "--force", "--skip-link", "cmake") >> brew_failed(dsl)
    error = raises Dev::Deps::Integration::PartialInstallError
    failure = error.failures.fetch(0).fetch(1)
    failure.is_a?(Dev::Deps::BrewIntegration::VersionMismatchError)
    failure.message.include?("cmake 4.4.6")
    failure.message.include?("4.4.5")
    failure.message.include?("'because' argument")
    failure.message.include?("dev deps update")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a tap that cannot be pinned is the per-dep failure, in git's words" do
    Given "a remote without the commit"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = converging_integration(dir, pinner)
    pin_error = Dev::Deps::TapPinner::PinError.new(tap: "homebrew/core", commit: COMMIT, step: "fetch", stderr: "fatal: remote error")

    When "installing"
    capture_io { integration.install_all([cmake_pin("4.4.5")]) }

    Then
    _ * pinner.pin! >> raises(pin_error)
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    _ * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    error = raises Dev::Deps::Integration::PartialInstallError
    failure = error.failures.fetch(0).fetch(1)
    failure.is_a?(Dev::Deps::TapPinner::PinError)
    failure.message.include?("fatal: remote error")
    0 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", any_parameters)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pin written before the lock recorded tap commits converges by a refreshed index and brew upgrade" do
    Given "a keg behind a legacy lock"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = converging_integration(dir, pinner)

    When "installing"
    capture_io { integration.install_all([legacy_cmake_pin("4.4.5")]) }

    Then "the index is refreshed (a checkpoint's is as old as the checkpoint), then brew upgrades the formula; no tap is touched"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.5")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    1 * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    1 * Open3.capture3(*cache_env(dir), "brew", "upgrade", "cmake") >> brew_ok
    0 * pinner.pin!(any_parameters)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed brew update is a warning; the upgrade still runs against the index brew has" do
    Given "an offline brew update"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    ui = RecordingUi.new
    integration = converging_integration(dir, typed_mock(Dev::Deps::TapPinner), ui: ui)

    When "installing"
    integration.install_all([legacy_cmake_pin("4.4.5")])

    Then "the refresh closed as the failure it was, the warning follows it as a note with brew's words, and the upgrade is its own spin"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.5")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    _ * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_failed("fatal: unable to access\n")
    1 * Open3.capture3(*cache_env(dir), "brew", "upgrade", "cmake") >> brew_ok
    ui.rows == [
      [:note, "cmake is 4.4.4 here — converging to the locked 4.4.5", 0],
      [:spin, "Refreshing brew's index", 0],
      [:note, "{{x}} brew update failed (fatal: unable to access) — upgrading from the index brew has", 0],
      [:spin, "Upgrading cmake", 0],
    ]
    ui.out_text.lines.map(&:chomp).include?("✗ Refreshing brew's index")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a keg still at another version after the upgrade fails with the re-lock remediation" do
    Given "brew's current formula is not the locked version either (the lock is behind brew), and no tap commit to pin"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = converging_integration(dir, typed_mock(Dev::Deps::TapPinner))

    When "installing"
    capture_io { integration.install_all([legacy_cmake_pin("4.4.5")]) }

    Then "the mismatch names what brew has and what the lock pins, and points at dev deps update"
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.6")
    _ * Open3.capture3(*cache_env(dir), "brew", "update") >> brew_ok
    _ * Open3.capture3(*cache_env(dir), "brew", "upgrade", "cmake") >> brew_ok
    error = raises Dev::Deps::Integration::PartialInstallError
    failure = error.failures.fetch(0).fetch(1)
    failure.is_a?(Dev::Deps::BrewIntegration::VersionMismatchError)
    failure.message.include?("cmake 4.4.6")
    failure.message.include?("4.4.5")
    failure.message.include?("dev deps update")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pinned taps never converge: the tap at its locked commit is the whole install path" do
    Given "pinned mode, with the formula already present at another version"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      pin_taps: true, tap_pinner: pinner,
    )

    When "installing"
    integration.install_all([cmake_pin("4.4.5")])

    Then "the mismatch is reported as is; the tap stays pinned for the image, brew's index is left alone"
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    1 * pinner.pin!("homebrew/core", COMMIT)
    0 * pinner.restore!(any_parameters)
    error = raises Dev::Deps::Integration::PartialInstallError
    error.failures.fetch(0).fetch(1).is_a?(Dev::Deps::BrewIntegration::VersionMismatchError)
    0 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", any_parameters)
    0 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "update")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "convergence writes escalate to the prefix owner like installs do" do
    Given "an unwritable brew prefix and a keg behind the lock"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
      tap_pinner: pinner, tty: false,
    )

    When "installing"
    capture_io { integration.install_all([cmake_pin("4.4.5")]) }

    Then "the update and the install both run as the prefix owner"
    _ * pinner.pin!
    _ * pinner.restore!
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.5")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.4")
    1 * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), owner_brew(prefix), "update") >> brew_ok
    1 * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), *PINNED_ENV, owner_brew(prefix), "install", "cmake") >> brew_ok

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "install_formula skips verification for a dep that locked no version (a tap formula brew reports none for)" do
    Given "a versionless brew dep"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
    )
    dep = Dev::Deps::Dependency.new(name: "wwise-cli", integration: :brew, group: :build,
      version: nil, hash: nil, metadata: { "tap" => "d3mlabs/d3mlabs" })

    When "installing"
    integration.install_all([dep])

    Then "the Cellar is read once for the batch, and nothing is written"
    1 * Open3.capture3(*list_argv("wwise-cli")) >> listing("wwise-cli 2024.1")
    0 * Open3.capture3(*cache_env(dir), "brew", any_parameters)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # --- A: pinned taps for image builds ----------------------------------------

  PINNED_ENV = ["HOMEBREW_NO_INSTALL_FROM_API=1", "HOMEBREW_NO_AUTO_UPDATE=1"].freeze

  test "install_all with pinned taps checks each tap out at its locked commit, then installs from the taps, not the API" do
    Given "a core formula and a tap formula, each locked with its tap commit"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      pin_taps: true, tap_pinner: pinner,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.3", hash: nil,
        metadata: { "tap_commit" => "3c67e3be", "format" => "bottle" }),
      Dev::Deps::Dependency.new(name: "wwise-cli", integration: :brew, group: :build, version: "1.0.0", hash: nil,
        metadata: { "tap" => "d3mlabs/d3mlabs", "tap_commit" => "e5810c4f", "format" => "source" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "both taps are pinned and brew is told to read them, not the API"
    1 * Open3.capture3(*list_argv("cmake", "wwise-cli")) >> listing("cmake 4.4.3", "wwise-cli 1.0.0")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake", "wwise-cli")) >> listing("cmake 4.4.3", missing: true)
    2 * Open3.capture3(*list_argv("cmake", "wwise-cli")) >> listing
    1 * pinner.pin!("homebrew/core", "3c67e3be")
    1 * pinner.pin!("d3mlabs/d3mlabs", "e5810c4f")
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "cmake") >> brew_ok
    1 * Open3.capture3(*cache_env(dir), *PINNED_ENV, "brew", "install", "d3mlabs/d3mlabs/wwise-cli") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all with pinned taps refuses a formula the lock has no tap commit for" do
    Given "a lock written before tap commits were recorded"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      pin_taps: true, tap_pinner: pinner,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.3", hash: nil,
        metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the stale lock fails loudly with the remediation, before anything is pinned or installed"
    error = raises Dev::Deps::BrewIntegration::UnpinnedFormulaError
    error.message.include?("cmake")
    error.message.include?("dev deps update")
    0 * pinner.pin!(anything, anything)
    0 * Open3.capture3(anything)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all with pinned taps refuses two formulae that pin one tap at different commits" do
    Given "two core formulae locked at different core commits"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      pin_taps: true, tap_pinner: pinner,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.3", hash: nil,
        metadata: { "tap_commit" => "aaaa" }),
      Dev::Deps::Dependency.new(name: "ninja", integration: :brew, group: :build, version: "1.12", hash: nil,
        metadata: { "tap_commit" => "bbbb" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then
    error = raises Dev::Deps::BrewIntegration::TapPinConflictError
    error.message.include?("homebrew/core")
    error.message.include?("aaaa")
    error.message.include?("bbbb")
    error.message.include?("run `dev deps update` to re-lock at one commit")
    0 * pinner.pin!(anything, anything)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all with pinned taps leaves casks to brew's own registry" do
    Given "a cask dep and pinned mode"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      pin_taps: true, tap_pinner: pinner,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "iterm2", integration: :cask, group: :app, version: "3.5", hash: nil,
        metadata: { "cask" => true }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "no tap is pinned for it"
    _ * Open3.capture3("brew", "list", "--versions", "--cask", "iterm2") >> listing("iterm2 3.5")
    0 * pinner.pin!(anything, anything)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the default tap pinner reads brew's taps directory and the declared taps' URLs" do
    Given "pinned mode without an injected pinner, a declared remote tap, and brew answering --repository"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    tap = Dev::Deps::Tap.new(name: "org/tap", url: "https://github.com/org/homebrew-tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      taps: [tap], pin_taps: true,
    )

    When "building the pinner"
    pinner = integration.send(:tap_pinner)

    Then
    _ * Open3.capture3("brew", "--repository") >> ["#{dir}/Homebrew\n", "", exit_status(0)]
    pinner.taps_root == Pathname("#{dir}/Homebrew/Library/Taps")
    pinner.remote_url("org/tap") == "https://github.com/org/homebrew-tap"
    pinner.remote_url("homebrew/core") == "https://github.com/homebrew/homebrew-core"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the default tap pinner cannot be built without brew" do
    Given "pinned mode and brew --repository failing"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir,
      pin_taps: true,
    )

    When "building the pinner"
    integration.send(:tap_pinner)

    Then
    _ * Open3.capture3("brew", "--repository") >> ["", "command not found", exit_status(1)]
    raises Dev::Deps::BrewIntegration::BrewUnavailableError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all registers a local file:// tap at its resolved path and publishes the tap env" do
    Given "an integration with a project dir and a local tap"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    tap = Dev::Deps::Tap.new(name: "local/tap", url: "file://#{dir}/brew-tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: store, taps: [tap], project_dir: dir, brew_prefix: dir,
    )

    When "installing all (no deps, taps only)"
    integration.install_all([])

    Then "the local tap env vars point at the resolved tap"
    1 * integration.system("brew", "tap", "local/tap", "#{dir}/brew-tap") >> true
    ENV["TAP_NAME"] == "local/tap"
    ENV["LOCAL_TAP_DIR"] == "#{dir}/brew-tap"

    Cleanup
    ENV.delete("TAP_NAME")
    ENV.delete("LOCAL_TAP_DIR")
    FileUtils.rm_rf(dir)
  end

  test "install_all registers a remote URL tap with its URL" do
    Given "an integration with a remote (non-file) tap"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    store = Dev::Deps::LocalStore.new(data_root: dir)
    tap = Dev::Deps::Tap.new(name: "org/tap", url: "https://github.com/org/homebrew-tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: store, taps: [tap], project_dir: dir, brew_prefix: dir,
    )

    When "installing all (no deps, taps only)"
    integration.install_all([])

    Then "brew tap received the URL (expectation verified by Mocha)"
    1 * integration.system("brew", "tap", "org/tap", "https://github.com/org/homebrew-tap") >> true

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "brew writes run unescalated when the prefix is writable by the current user" do
    Given "an integration whose brew prefix is writable"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      brew_prefix: prefix,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.3.4", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "brew ran directly, no sudo (Mocha-verified)"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.3.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_ok

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "headless, brew writes escalate to the prefix owner with sudo -n when the prefix is not writable" do
    Given "an integration whose brew prefix is owned read-only, and no terminal"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      brew_prefix: prefix, tty: false,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.3.4", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "brew ran through sudo -n as the prefix owner (Mocha-verified)"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.3.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), owner_brew(prefix), "install", "cmake") >> brew_ok

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  # dev#570: the operator's `dev up` on a Linux build host meets a prefix
  # that is the runner user's by rule (dev#337). Project pins are the
  # operator's own `dev up` to converge — no job converges their checkout
  # — so at a terminal the escalation asks for their password instead of
  # refusing with `-n`. No sudoers line is written for it: a sudoer gains
  # nothing from one, and dev builds no new grant.
  test "at a terminal, an escalated write asks the caller's password: sudo -u <owner>, no -n" do
    Given "an unwritable prefix and a human at the terminal"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    ui = RecordingUi.new
    integration = Dev::Deps::BrewIntegration.new(
      repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
      tty: true, ui: ui,
    )

    When "installing"
    integration.install_all([legacy_cmake_pin("4.3.4")])

    Then "sudo may prompt (Mocha-verified argv), and the write is a step naming whose brew it is, since sudo owns the terminal"
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.3.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3("sudo", "-u", owner, cache_assignment(dir), owner_brew(prefix), "install", "cmake") >> brew_ok
    ui.rows == [[:step, "Installing cmake (sudo -u #{owner})", 0]]

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "at a terminal, a refused sudo (#{shape}) names the fix — #{remedy} — never the agent's WANTED posture, never a register" do
    Given "an unwritable prefix, a terminal, and a sudo that refuses the caller: #{shape}"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
      tty: true,
    )

    When "installing"
    integration.install_all([legacy_cmake_pin("4.3.4")])

    Then "the failure names the owner and the one fix, nothing to explain"
    _ * Open3.capture3(*list_argv("cmake")) >> listing
    _ * Open3.capture3("sudo", "-u", owner, cache_assignment(dir), owner_brew(prefix), "install", "cmake") >> brew_failed(refusal)
    error = raises Dev::Deps::Integration::PartialInstallError
    message = error.failures.fetch(0).fetch(1).message
    message.include?("brew install cmake runs as #{owner}")
    message.include?(remedy)
    !message.include?("WANTED:")
    !message.include?("dev runner register")

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)

    Where
    shape                     | refusal                                                                                                 | remedy
    "a mistyped password"     | "sudo: 3 incorrect password attempts\n"                                                                 | "your password was not accepted — re-run `dev up` and retype it"
    "no sudoer"               | "#{Etc.getpwuid(Process.uid).name} is not in the sudoers file.\n"                                       | "you cannot sudo on this host — have a sudoer run `dev up` in this checkout"
    "no rule for the command" | "Sorry, user #{Etc.getpwuid(Process.uid).name} is not allowed to execute '/x/brew' as root on host.\n" | "you cannot sudo on this host — have a sudoer run `dev up` in this checkout"
  end

  test "an escalated write keeps brew in sudo's command position: assignments go to sudo, no env, the executable by path" do
    Given "an unwritable prefix and a pinned-taps install, the longest environment a write carries"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    pinner = typed_mock(Dev::Deps::TapPinner)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
      pin_taps: true, tap_pinner: pinner, tty: false,
    )

    When "installing"
    integration.install_all([cmake_pin("4.4.5")])

    Then "sudoers matches the command, so the command is the owner's brew and every variable is a sudo assignment before it"
    _ * pinner.pin!
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.5")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    1 * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), *PINNED_ENV, owner_brew(prefix), "install", "cmake") >> brew_ok

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "sudo refusing the assignments is the no-edge posture too" do
    Given "an unwritable prefix and a sudo rule without SETENV for the assignments"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
      tty: false,
    )
    refusal = "sudo: sorry, you are not allowed to set the following environment variables: HOMEBREW_CACHE\n"

    When "installing"
    integration.install_all([legacy_cmake_pin("4.3.4")])

    Then "the failure says this user may not write the owner's prefix, and names the WANTED posture, never a register"
    _ * Open3.capture3(*list_argv("cmake")) >> listing
    _ * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), owner_brew(prefix), "install", "cmake") >> brew_failed(refusal)
    error = raises Dev::Deps::Integration::PartialInstallError
    message = error.failures.fetch(0).fetch(1).message
    message.include?("sudo -n was refused")
    message.include?("`WANTED: brew install cmake as #{owner} — <what needed it>`")
    !message.include?("dev runner register")

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  # dev#569: no host grants the agent a brew edge, so a refusal is the
  # posture — the pin is the owner's to converge, the job reports a
  # WANTED — and never a missing sudoers line register would write.
  test "headless, a sudo refusal names the WANTED posture, not a sudoers edge to re-converge" do
    Given "an unwritable prefix, no terminal, and a sudo -n that refuses (no sudoers edge)"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      brew_prefix: prefix, tty: false,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.3.4", hash: nil, metadata: {}),
    ]

    When "installing all and capturing the aggregate error"
    error = nil
    begin
      integration.install_all(deps)
    rescue StandardError => e
      error = e
    end

    Then "the failure names the owner, says the agent writes no prefix, and spells the WANTED line"
    _ * Open3.capture3(*list_argv("cmake")) >> listing
    _ * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), owner_brew(prefix), "install", "cmake") >>
      brew_failed("sudo: a password is required\n")
    error.is_a?(Dev::Deps::Integration::PartialInstallError)
    message = error.failures[0][1].message
    message.include?("brew install cmake needs the prefix owner (#{owner}) and sudo -n was refused")
    message.include?("the agent writes no prefix")
    message.include?("`WANTED: brew install cmake as #{owner} — <what needed it>`")
    !message.include?("dev runner register")

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "tap registration escalates with the same prefix-owner rule, in the caller's shape — #{shape}" do
    Given "a remote tap and an unwritable brew prefix, #{shape}"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    tap = Dev::Deps::Tap.new(name: "org/tap", url: "https://github.com/org/homebrew-tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      taps: [tap], project_dir: dir, brew_prefix: prefix, tty: tty,
    )

    When "installing all (no deps, taps only)"
    integration.install_all([])

    Then "brew tap ran through sudo as the prefix owner, -n only headless (Mocha-verified)"
    1 * integration.system("sudo", *sudo_options, "-u", owner, owner_brew(prefix), "tap", "org/tap", "https://github.com/org/homebrew-tap") >> true

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)

    Where
    shape           | tty   | sudo_options
    "headless"      | false | ["-n"]
    "at a terminal" | true  | []
  end

  test "a URL-less tap registers by name alone and a failure raises without the escalation hint" do
    Given "a tap with no URL and a writable brew prefix, where brew tap fails"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    tap = Dev::Deps::Tap.new(name: "org/tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      taps: [tap], project_dir: dir, brew_prefix: dir,
    )

    When "installing all (no deps, taps only)"
    error = assert_raises(Dev::Deps::BrewIntegration::TapRegistrationError) do
      integration.install_all([])
    end

    Then "the error names the tap and carries no escalation hint (we were not escalated)"
    _ * integration.system("brew", "tap", "org/tap") >> false
    error.message.include?("brew tap org/tap")
    !error.message.include?("WANTED:")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a headless escalated tap failure carries the owner's name and the WANTED posture, never a register" do
    Given "a URL-less tap, an unwritable brew prefix and no terminal, where the escalated brew tap fails"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    tap = Dev::Deps::Tap.new(name: "org/tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      taps: [tap], project_dir: dir, brew_prefix: prefix, tty: false,
    )

    When "installing all (no deps, taps only)"
    error = assert_raises(Dev::Deps::BrewIntegration::TapRegistrationError) do
      integration.install_all([])
    end

    Then "the error names the owner the write was escalated to and the WANTED line to report"
    _ * integration.system("sudo", "-n", "-u", owner, owner_brew(prefix), "tap", "org/tap") >> false
    error.message.include?("escalated to the brew prefix owner #{owner}")
    error.message.include?("`WANTED: brew tap <tap> as #{owner} — <what needed it>`")
    !error.message.include?("dev runner register")

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "an escalated tap failure at a terminal names a sudoer's `dev up`, not the WANTED posture" do
    Given "a URL-less tap, an unwritable brew prefix and a terminal, where the escalated brew tap fails"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    tap = Dev::Deps::Tap.new(name: "org/tap")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      taps: [tap], project_dir: dir, brew_prefix: prefix, tty: true,
    )

    When "installing all (no deps, taps only)"
    error = assert_raises(Dev::Deps::BrewIntegration::TapRegistrationError) do
      integration.install_all([])
    end

    Then "the error names the owner and the human's remedy"
    _ * integration.system("sudo", "-u", owner, owner_brew(prefix), "tap", "org/tap") >> false
    error.message.include?("escalated to the brew prefix owner #{owner}")
    error.message.include?("retype your password or have a sudoer run `dev up` here")
    !error.message.include?("WANTED:")
    !error.message.include?("dev runner register")

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  # dev#568: the prefix is the machine's one resolution (Settings.brew_prefix),
  # not a `brew --prefix` subprocess of its own — the same answer every other
  # brew-facing part of dev reads, with no brew on PATH required.
  test "an integration with no injected prefix takes the machine's resolved brew prefix" do
    Given "HOMEBREW_PREFIX naming a prefix, and an integration with no injected one"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    saved = ENV["HOMEBREW_PREFIX"]
    ENV["HOMEBREW_PREFIX"] = dir
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
    )

    Expect "the resolved prefix, with no brew called for it"
    integration.send(:brew_prefix) == dir

    Cleanup
    saved ? ENV["HOMEBREW_PREFIX"] = saved : ENV.delete("HOMEBREW_PREFIX")
    FileUtils.rm_rf(dir)
  end

  test "brew_prefix is nil on a machine without brew, so writes run unescalated" do
    Given "an integration on a machine whose brew prefix resolves to nothing"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: nil,
    )

    Expect "the prefix is nil and escalation is empty"
    integration.send(:brew_prefix).nil?
    integration.send(:escalation) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A fake Cellar: `<prefix>/Cellar/<formula>/<keg>/bin` for each keg named,
  # so activation can be tested against real directories.
  #
  # @param prefix [String] the fake brew prefix
  # @param kegs [Hash{String => Array<String>}] formula → keg directory names
  # @return [void]
  def lay_cellar(prefix, kegs)
    kegs.each do |formula, versions|
      versions.each { |version| FileUtils.mkdir_p(File.join(prefix, "Cellar", formula, version, "bin")) }
    end
  end

  # @param dir [String] project root
  # @return [String] what the brew activation file holds, "" when absent
  def brew_lisp(dir)
    path = File.join(dir, ".shadowenv.d", Dev::Deps::BrewIntegration::LISP_FILENAME)
    File.exist?(path) ? File.read(path) : ""
  end

  test "install_all activates the locked keg's bin, not the other kegs brew has" do
    Given "two kegs of cmake on the machine, the lock pinning the older one (brew revision suffix and all)"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "cmake" => ["4.4.3_1", "4.5.0"])
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.4.3", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the project PATH gets the 4.4.3 keg and nothing of 4.5.0"
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.3_1 4.5.0")
    _ * Kernel.system >> true
    brew_lisp(dir).include?(%((env/prepend-to-pathlist "PATH" "#{prefix}/Cellar/cmake/4.4.3_1/bin")))
    !brew_lisp(dir).include?("4.5.0")
    brew_lisp(dir).include?('(provide "brew" "cmake@4.4.3")')

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all activates versioned formulae under their formula name and skips kegs without a bin" do
    Given "llvm@18 with a bin and a library-only keg, both locked"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "llvm@18" => ["18.1.8"])
    FileUtils.mkdir_p(File.join(prefix, "Cellar", "libyaml", "0.2.5", "lib"))
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "llvm", integration: :brew, group: :build,
        version: "18.1.8", hash: nil, metadata: { "version_suffix" => "18" }),
      Dev::Deps::Dependency.new(name: "libyaml", integration: :brew, group: :build,
        version: "0.2.5", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "only the keg with a bin is on PATH; the provide names both"
    _ * Open3.capture3(*list_argv("llvm@18", "libyaml")) >> listing("llvm@18 18.1.8", "libyaml 0.2.5")
    _ * Kernel.system >> true
    brew_lisp(dir).include?(%("#{prefix}/Cellar/llvm@18/18.1.8/bin"))
    !brew_lisp(dir).include?("libyaml/0.2.5")
    brew_lisp(dir).include?('(provide "brew" "libyaml@0.2.5 llvm@18@18.1.8")')

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all activates nothing for casks or for a dep that locked no version" do
    Given "a cask and an unversioned tap formula"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "wwise-cli" => ["0.3.0"])
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "docker", integration: :cask, group: :default,
        version: nil, hash: nil, metadata: { "cask" => true }),
      Dev::Deps::Dependency.new(name: "wwise-cli", integration: :brew, group: :build,
        version: nil, hash: nil, metadata: { "tap" => "d3mlabs/d3mlabs" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the activation file names the unversioned formula and prepends nothing"
    _ * Open3.capture3(*list_argv("wwise-cli")) >> listing("wwise-cli 0.3.0")
    _ * Open3.capture3("brew", "list", "--versions", "--cask", "docker") >> listing("docker 4.30.0")
    _ * Kernel.system >> true
    brew_lisp(dir) == %((provide "brew" "wwise-cli")\n)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all hands an interpreter pin's keg to its language activation, after the PATH activation" do
    Given "a locked Ruby, its keg in the Cellar, and the Ruby activation as a collaborator"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "ruby@4.0.9" => ["4.0.9"], "cmake" => ["4.4.3"])
    ruby_activation = typed_mock(Module)
    store = Dev::Deps::LocalStore.new(data_root: dir)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: store,
      project_dir: dir, project_name: "snappy", brew_prefix: prefix, interpreters: { ruby: ruby_activation },
    )
    deps = [
      Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :app,
        version: "4.0.9", hash: nil, metadata: { "tap" => "d3mlabs/d3mlabs", "version_suffix" => "4.0.9" }),
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.4.3", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the keg is on the project PATH like any formula, and the Ruby activation gets the keg, the locked version, the project's name and the store"
    _ * Open3.capture3(*list_argv("ruby@4.0.9", "cmake")) >> listing("ruby@4.0.9 4.0.9", "cmake 4.4.3")
    _ * Kernel.system >> true
    1 * ruby_activation.activate!(keg: Pathname(prefix) / "Cellar" / "ruby@4.0.9" / "4.0.9", version: "4.0.9",
      project_root: Pathname(dir), project_name: "snappy", store: store)
    brew_lisp(dir).include?(%("#{prefix}/Cellar/ruby@4.0.9/4.0.9/bin"))
    brew_lisp(dir).include?('(provide "brew" "cmake@4.4.3 ruby@4.0.9@4.0.9")')

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "keg answers a pin's Cellar keg by locked version, brew's revision suffix included; no keg is KegNotFoundError" do
    Given "a Cellar with ruby@4.0.6 at a revised keg and no python"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "ruby@4.0.6" => ["4.0.6_1"])
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
    )
    ruby = Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :app,
      version: "4.0.6", hash: nil, metadata: { "version_suffix" => "4.0.6", "tap" => "d3mlabs/d3mlabs" })
    python = Dev::Deps::Dependency.new(name: "python", integration: :python, group: :app,
      version: "3.12.8", hash: nil, metadata: { "version_suffix" => "3.12" })

    When
    keg = integration.keg(ruby)
    error = assert_raises(Dev::Deps::BrewIntegration::KegNotFoundError) { integration.keg(python) }

    Then
    keg == Pathname(File.join(prefix, "Cellar", "ruby@4.0.6", "4.0.6_1"))
    error.message.include?("python@3.12 3.12.8")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises when an interpreter pin's keg is not in the Cellar" do
    Given "a locked Python whose keg brew does not have"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    python_activation = typed_mock(Module)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, project_name: "snappy", brew_prefix: prefix, interpreters: { python: python_activation },
    )
    deps = [
      Dev::Deps::Dependency.new(name: "python", integration: :python, group: :app,
        version: "3.12.8", hash: nil, metadata: { "version_suffix" => "3.12" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "an interpreter with no keg to activate is an error, not a silent skip — nothing would run under it"
    _ * Open3.capture3(*list_argv("python@3.12")) >> listing("python@3.12 3.12.8")
    _ * Kernel.system >> true
    0 * python_activation.activate!
    error = raises Dev::Deps::BrewIntegration::KegNotFoundError
    error.message.include?("python@3.12")
    error.message.include?("3.12.8")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all refuses to activate an interpreter pin for a project it knows the root of but not the name" do
    Given "a locked Python with its keg, and an integration built with a project dir and no project name"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "python@3.12" => ["3.12.8"])
    python_activation = typed_mock(Module)
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix, interpreters: { python: python_activation },
    )
    deps = [
      Dev::Deps::Dependency.new(name: "python", integration: :python, group: :app,
        version: "3.12.8", hash: nil, metadata: { "version_suffix" => "3.12" }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the activation, which homes the project's state by its name, is never reached; the error names the project"
    _ * Open3.capture3(*list_argv("python@3.12")) >> listing("python@3.12 3.12.8")
    _ * Kernel.system >> true
    0 * python_activation.activate!
    error = raises Dev::Deps::BrewIntegration::ProjectNameRequiredError
    error.message.include?(dir)
    error.message.include?("project_name")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all without a project dir neither activates nor retains" do
    Given "an integration built with no project (the image bootstrap's shape)"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "cmake" => ["4.4.3"])
    brew_env = Dev::BrewEnv.new(path: Pathname(dir) / "brew.env")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      brew_prefix: prefix, brew_env: brew_env,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.4.3", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "no shadowenv file and no brew.env were written"
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.3")
    0 * Dev::ShadowenvPath.setup!
    !File.exist?(File.join(dir, "brew.env"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all records every locked formula in brew's no-cleanup list, casks aside" do
    Given "a project with two formulae and a cask, and an empty brew.env"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "cmake" => ["4.4.3"], "llvm@18" => ["18.1.8"])
    brew_env = Dev::BrewEnv.new(path: Pathname(dir) / "brew.env")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix, brew_env: brew_env,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.4.3", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "llvm", integration: :brew, group: :build,
        version: "18.1.8", hash: nil, metadata: { "version_suffix" => "18" }),
      Dev::Deps::Dependency.new(name: "docker", integration: :cask, group: :default,
        version: nil, hash: nil, metadata: { "cask" => true }),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "brew is told to keep both formulae's kegs"
    _ * Open3.capture3(*list_argv("cmake", "llvm@18")) >> listing("cmake 4.4.3", "llvm@18 18.1.8")
    _ * Open3.capture3("brew", "list", "--versions", "--cask", "docker") >> listing("docker 4.30.0")
    _ * Kernel.system >> true
    brew_env.no_cleanup_formulae == ["cmake", "llvm@18"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all leaves brew.env alone when brew writes are escalated to another prefix owner" do
    Given "a prefix this user cannot write: brew.env is the owner's, not ours"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "cmake" => ["4.4.3"])
    FileUtils.chmod(0o555, prefix)
    brew_env = Dev::BrewEnv.new(path: Pathname(dir) / "brew.env")
    ui = RecordingUi.new
    integration = Dev::Deps::BrewIntegration.new(
      repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix, brew_env: brew_env, ui: ui,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.4.3", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the keg is still activated for this project, retention is skipped and said so, after the facts"
    _ * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.4.3")
    _ * Kernel.system >> true
    brew_lisp(dir).include?("cmake/4.4.3/bin")
    !File.exist?(File.join(dir, "brew.env"))
    ui.rows == [
      [:note, "{{v}} cmake 4.4.3 already installed", 0],
      [:note, "{{v}} activated 1 keg bin(s) on the project PATH (.shadowenv.d/515_brew.lisp)", 0],
      [:note, "brew writes are escalated to the prefix owner; not recording locked formulae in this user's brew.env", 0],
    ]

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "install_all activates and retains what installed, then raises for what did not" do
    Given "two formulae, one of which brew fails to install"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "cmake" => ["4.4.3"])
    brew_env = Dev::BrewEnv.new(path: Pathname(dir) / "brew.env")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      project_dir: dir, brew_prefix: prefix, brew_env: brew_env,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build,
        version: "4.4.3", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "ninja", integration: :brew, group: :build,
        version: "1.12.1", hash: nil, metadata: {}),
    ]

    When "installing all"
    error = assert_raises(Dev::Deps::Integration::PartialInstallError) { integration.install_all(deps) }

    Then "cmake is on PATH and retained; ninja is in neither; the aggregate still raises"
    _ * Open3.capture3(*list_argv("cmake", "ninja")) >> listing("cmake 4.4.3", missing: true)
    1 * Open3.capture3(*cache_env(dir), "brew", "install", "ninja") >> brew_failed("boom")
    _ * Kernel.system >> true
    brew_lisp(dir).include?("cmake/4.4.3/bin")
    !brew_lisp(dir).include?("ninja")
    brew_env.no_cleanup_formulae == ["cmake"]
    error.message.include?("ninja")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "brew is the host prerequisite: the installer runs its batch before every other" do
    Expect
    Dev::Deps::BrewIntegration.host_prerequisite? == true
  end

  test "resolve_file_url resolves a ./ path against the project dir" do
    Given "an integration with a project dir and a project-relative file URI"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    integration = Dev::Deps::BrewIntegration.new(
      ui: RecordingUi.new, repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), project_dir: dir,
    )
    relative_uri = URI::Generic.new("file", nil, nil, nil, nil, "./brew-tap", nil, nil, nil)

    When "resolving"
    path = integration.send(:resolve_file_url, relative_uri, Pathname(dir))

    Then
    path == File.expand_path(File.join(dir, "brew-tap"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the batch speaks through its Ui (dev#573): a fresh formula is a spin (brew is ours), a tap a step, a satisfied pin a fact, the activation a fact" do
    Given "a tap to register, one formula brew lacks and one it has at the locked version, over a recording Ui"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    lay_cellar(prefix, "cmake" => ["4.4.3"])
    ui = RecordingUi.new
    tap = Dev::Deps::Tap.new(name: "org/tap")
    integration = Dev::Deps::BrewIntegration.new(
      repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir),
      taps: [tap], project_dir: dir, brew_prefix: prefix, ui: ui,
    )
    deps = [
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.3", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "ninja", integration: :brew, group: :build, version: "1.12.1", hash: nil, metadata: {}),
    ]

    When "installing all"
    integration.install_all(deps)

    Then "the tap is a step (brew tap owns the terminal), the install a spin, then the facts in order"
    _ * integration.system("brew", "tap", "org/tap") >> true
    1 * Open3.capture3(*list_argv("cmake", "ninja")) >> listing("cmake 4.4.3", "ninja 1.12.1")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake", "ninja")) >> listing("cmake 4.4.3", missing: true)
    _ * Open3.capture3(*cache_env(dir), "brew", "install", "ninja") >> brew_ok
    ui.rows == [
      [:step, "Registering the tap org/tap", 0],
      [:spin, "Installing ninja", 0],
      [:note, "{{v}} cmake 4.4.3 already installed", 0],
      [:note, "{{v}} activated 1 keg bin(s) on the project PATH (.shadowenv.d/515_brew.lisp)", 0],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an escalated write is a step, named for the owner whose brew it writes: sudo owns the terminal" do
    Given "an unwritable prefix and a formula brew lacks"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    prefix = File.join(dir, "homebrew")
    FileUtils.mkdir_p(prefix)
    FileUtils.chmod(0o555, prefix)
    owner = Etc.getpwuid(File.stat(prefix).uid).name
    ui = RecordingUi.new
    integration = Dev::Deps::BrewIntegration.new(
      repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: prefix,
      tty: false, ui: ui,
    )

    When "installing"
    integration.install_all([legacy_cmake_pin("4.3.4")])

    Then
    1 * Open3.capture3(*list_argv("cmake")) >> listing("cmake 4.3.4")
    # Mocha serves the latest declared match first, so earlier reads are declared after later ones.
    2 * Open3.capture3(*list_argv("cmake")) >> listing
    _ * Open3.capture3("sudo", "-n", "-u", owner, cache_assignment(dir), owner_brew(prefix), "install", "cmake") >> brew_ok
    ui.rows == [[:step, "Installing cmake (sudo -u #{owner})", 0]]

    Cleanup
    FileUtils.chmod(0o755, prefix)
    FileUtils.rm_rf(dir)
  end

  test "a failing write closes its spin as ✗ and the batch's aggregate carries brew's words" do
    Given "a formula brew refuses"
    dir = Dir.mktmpdir("dev-brew-int-test-")
    ui = RecordingUi.new
    integration = Dev::Deps::BrewIntegration.new(
      repository: Dev::Deps::BrewRepository.new, store: Dev::Deps::LocalStore.new(data_root: dir), brew_prefix: dir, ui: ui,
    )

    When "installing"
    integration.install_all([legacy_cmake_pin("4.3.4")])

    Then
    _ * Open3.capture3(*list_argv("cmake")) >> listing
    _ * Open3.capture3(*cache_env(dir), "brew", "install", "cmake") >> brew_failed("Error: no bottle\n")
    error = raises Dev::Deps::Integration::PartialInstallError
    error.failures.map(&:first) == ["cmake"]
    error.failures[0][1].is_a?(Dev::Deps::BrewIntegration::InstallError)
    ui.rows == [[:spin, "Installing cmake", 0]]
    ui.out_text.lines.map(&:chomp) == ["✗ Installing cmake"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "IndexUpdateError carries brew's words, trimmed" do
    Expect
    Dev::Deps::BrewIntegration::IndexUpdateError.new(stderr: "fatal: unable to access\n").message == "brew update failed (fatal: unable to access)"
  end
end

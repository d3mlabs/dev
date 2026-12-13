# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/cli/flag_vocabulary"
require "dev/cli/command"
require "dev/cli/deploy_selector"
require "dev/deps/brew_repository"
require "dev/deps/ficsit_repository"
require "dev/deps/lockfile_store"
require "dev/lifecycle"
require "support/fake_ficsit_client"
require "support/fake_gh"
require "support/recording_ui"
require "support/release_fixtures"
require "fileutils"
require "pathname"
require "time"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::DeploySelectorTest < Minitest::Test
  include ReleaseFixtures

  NOON = Time.utc(2026, 11, 4, 12, 0, 0)
  CLEAN = Dev::Lifecycle::GitState.new(sha: "3f2a1c9d8e7b", dirty: false)
  MOVED_ON = Dev::Lifecycle::GitState.new(sha: "0000aaaa1111", dirty: false)
  TAG = Dev::Lifecycle::ReleaseTag.new("1.2.0")

  # A node declaring exactly the selector's flags, so the words parse the
  # way the verb's argv does.
  class SelectingVerb < Dev::Cli::LifecycleCommand
    Env = type_member { { fixed: String } }

    def desc
      "selects"
    end

    def flags
      Dev::Cli::DeploySelector::FLAGS
    end

    def before(args:, context:)
      Dev::Cli::Dispatch::Outcome::Done.new
    end

    def seam(env, context:); end

    def after(env, context:); end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("deploy-selector-"))
    @gh = FakeGh.new
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def store(declarations: all_declarations)
    Dev::Lifecycle::Store.new(project_name: "cellbound-3d", targets: declarations, data_root: @root.to_s)
  end

  def release_archives(declarations: all_declarations)
    Dev::Lifecycle::ReleaseArchives.new(releases: Dev::Lifecycle::GithubReleases.new(gh: @gh), store: store(declarations:), targets: declarations)
  end

  def channel(*patterns, declarations: all_declarations)
    Dev::Lifecycle::Channel.new(
      name: "staging", accepts: patterns.map { |name| Dev::Lifecycle::TargetPattern.parse(name, declarations) },
      publisher: Dev::Lifecycle::PublisherSpec::Script.new(command: "./bin/stage"),
    )
  end

  def stamp(build_name, state: CLEAN, declarations: all_declarations)
    store(declarations:).stamp(
      Dev::Lifecycle::Manifest::Artifact.new(
        stamp: Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: NOON),
        target: target(build_name, declarations:), state:, packaged_at: NOON, builder: "script", builder_version: nil,
        build_id: Dev::Lifecycle::BuildId.new("1.2.0+#{state.sha}"), archive: "#{build_name}.zip", archive_sha256: "ab" * 32,
      ),
    )
  end

  # The selector over this project's lock — none, unless a test writes one
  # at @root — and the repositories its pins need read back through.
  def select(channel, *words, state: CLEAN, declarations: all_declarations)
    exports = Dev::Lifecycle::ExportedPins.new(
      closure: Dev::Lifecycle::Closure.new(declarations:, lock_groups: lock_store.read.integrations_by_group, kinds: Dev::Deps::Registry.kinds),
      lock_store:,
      repositories: {
        ficsit: Dev::Deps::FicsitRepository.new(ui: RecordingUi.new, client: FakeFicsitClient.new({})),
        brew: Dev::Deps::BrewRepository.new,
      },
      kinds: Dev::Deps::Registry.kinds,
      entries: Dev::Deps::LockEntry.new,
    )
    Dev::Cli::DeploySelector.new(channel:, store: store(declarations:), release_archives: release_archives(declarations:), exports:)
      .select(parsed_args(SelectingVerb.new, words), state:)
  end

  def lock_store
    Dev::Deps::LockfileStore.new(dir: @root)
  end

  test "the selection is the channel, whole: one artifact per target it accepts, in accept order, from the store on the testing track" do
    Given "a channel over the client's dev targets on both platforms and the gem; the store holds them"
    stamp("cellbound-3d-win64-dev")
    stamp("cellbound-3d-linux64-dev")
    stamp("rspock")

    When
    selection = select(channel("cellbound-3d-dev", "rspock"))

    Then "and a selection from the store is for the testing track: working artifacts never touch live"
    selection.shipments.map(&:name) == ["cellbound-3d-win64-dev", "cellbound-3d-linux64-dev", "rspock"]
    selection.shipments.first.archive == store.root / "cellbound-3d-win64-dev" / "cellbound-3d-win64-dev.zip"
    selection.shipments.first.provenance == Dev::Lifecycle::Provenance::Store.new(state: CLEAN, packaged_at: NOON)
    selection.shipments.map(&:exports).uniq == [[]]
    selection.stale == []
    selection.track == Dev::Lifecycle::Track::Testing
    @gh.calls.empty?
  end

  test "a store artifact carries what its build exports, read from this host's lock: the pins of the groups its target exports" do
    Given "a lock pinning SML in the root group, which the client exports, and the client's dev artifact"
    (@root / "deps.lock").write(<<~YAML)
      ficsit:
        SML:
          group: project
          version: 3.11.1
          targets:
            SML-win64:
              hash: SHA256=aa
    YAML
    stamp("cellbound-3d-win64-dev")

    When
    selection = select(channel("cellbound-3d-win64-dev"))

    Then "the shipment says what the archive was built against — what the publisher declares at the destination, the pin carried"
    selection.shipments.map(&:exports) == [[
      Dev::Deps::PublishedPin.new(
        address: Dev::Deps::PackageAddress.new(integration: :ficsit, name: "SML"), version: "3.11.1", targets: ["SML-win64"],
        metadata: { "targets" => { "SML-win64" => { "hash" => "SHA256=aa" } } },
      ),
    ]]
  end

  test "a store artifact carries what its build carries for the integrations, read from this host's lock, apart from its exports" do
    Given "a lock pinning xcodes in the xcode group; dev-core carries the xcode integration"
    (@root / "deps.lock").write(XCODES_LOCK)
    stamp("dev-core", declarations: carrying_declarations)

    When
    selection = select(channel("dev-core", declarations: carrying_declarations), declarations: carrying_declarations)

    Then
    selection.shipments.map(&:carries) == [XCODES_CARRIED]
    selection.shipments.map(&:exports) == [[]]
    selection.shipments.map(&:deps) == [[]]
  end

  test "a store artifact carries what its build installs at a destination, read from this host's lock: the pins of its closure" do
    Given
    (@root / "deps.lock").write(XCODES_LOCK)
    stamp("xcode-integration", declarations: carrying_declarations)

    When
    selection = select(channel("xcode-integration", declarations: carrying_declarations), declarations: carrying_declarations)

    Then
    selection.shipments.map(&:deps) == [XCODES_CARRIED.by_group.fetch(:xcode)]
  end

  test "nothing at deploy time narrows the channel: a positional is refused, naming the channel's definition" do
    Given
    stamp("cellbound-3d-win64-dev")

    When
    select(channel("cellbound-3d-win64-dev", "rspock"), "cellbound-3d-win64-dev")

    Then
    error = raises(Dev::Cli::DeploySelector::UnexpectedArgumentError)
    error.message == "deploy ships the channel whole and takes no target: got \"cellbound-3d-win64-dev\" — " \
                     "channel 'staging' ships cellbound-3d-win64-dev, rspock, as its `targets:` declares"
  end

  test "--release selects from the release's archives instead: downloaded, verified, the live track, the tag as provenance" do
    Given "a release carrying the release config of each client platform and the gem; the store empty"
    release_on(@gh, { "cellbound-3d-win64-release" => "win", "cellbound-3d-linux64-release" => "linux", "rspock" => "gem" })

    When
    selection = select(channel("cellbound-3d-release", "rspock"), "--release", "1.2.0")

    Then
    selection.shipments.map(&:name) == ["cellbound-3d-win64-release", "cellbound-3d-linux64-release", "rspock"]
    selection.shipments.map(&:archive) == ["cellbound-3d-win64-release", "cellbound-3d-linux64-release", "rspock"].map { |name| store.release_dir(TAG) / "#{name}-1.2.0.zip" }
    selection.shipments.map(&:provenance).uniq == [Dev::Lifecycle::Provenance::Release.new(tag: TAG, sha: RELEASE_SHA)]
    selection.stale == []
    selection.track == Dev::Lifecycle::Track::Live
  end

  test "a release carrying another config of an accepted target does not substitute: the channel's target is the one shipped" do
    Given "the release carries both configs of win64; the channel ships dev"
    release_on(@gh, { "cellbound-3d-win64-dev" => "wd", "cellbound-3d-win64-release" => "wr" })

    Expect
    select(channel("cellbound-3d-win64-dev"), "--release", "1.2.0").shipments.map(&:name) == ["cellbound-3d-win64-dev"]
  end

  test "a target the release carries no archive of is refused: deploy adds nothing to a release" do
    Given "a release of the gem only; the store holds the client, which must not substitute"
    stamp("cellbound-3d-win64-release")
    release_on(@gh, { "rspock" => "gem" })

    When
    select(channel("cellbound-3d-win64-release"), "--release", "1.2.0")

    Then
    error = raises(Dev::Cli::DeploySelector::NotInReleaseError)
    error.message == "v1.2.0 carries no archive of cellbound-3d-win64-release; it carries rspock — " \
                     "a release ships what `release:` cut into it; deploy adds nothing"
    @gh.downloaded("v1.2.0") == [["release.json"]]
  end

  test "--allow-stale beside --release is refused: a release is at its tag" do
    When
    select(channel("rspock"), "--release", "1.2.0", "--allow-stale")

    Then
    raises(Dev::Cli::DeploySelector::AllowStaleWithReleaseError)
    @gh.calls.empty?
  end

  test "a --release that names no release, or no tag, is the source's own refusal: #{what}" do
    Given
    @gh.refuses(["release", "view"], with: "release not found")

    When
    select(channel("rspock"), "--release", version)

    Then
    raises(error_class)

    Where
    what                | version   | error_class
    "an uncut version"  | "9.9.9"   | Dev::Lifecycle::ReleaseArchives::NoReleaseError
    "not a version"     | "a b"     | Dev::Lifecycle::ReleaseTag::InvalidVersionError
  end

  test "another config of an accepted target in the store does not substitute: the channel's target is the one looked for" do
    Given "the store holds the release config; the channel ships dev"
    stamp("cellbound-3d-win64-release")

    When
    select(channel("cellbound-3d-win64-dev"))

    Then
    error = raises(Dev::Cli::DeploySelector::MissingArtifactError)
    error.message == "no artifact of cellbound-3d-win64-dev in the store — `dev package cellbound-3d-win64-dev` first; deploy never builds"
  end

  test "a missing artifact is refused with the package command that makes it: deploy never builds" do
    When
    select(channel("cellbound-3d-steamworks"))

    Then
    error = raises(Dev::Cli::DeploySelector::MissingArtifactError)
    error.message == "no artifact of cellbound-3d-steamworks-win64-release in the store — " \
                     "`dev package cellbound-3d-steamworks-win64-release` first; deploy never builds"
  end

  test "a stale artifact is refused unless --allow-stale, which ships it and reports it as stale" do
    Given "the win64 artifact from an older commit, the linux64 one from this one"
    stamp("cellbound-3d-win64-dev", state: MOVED_ON)
    stamp("cellbound-3d-linux64-dev")
    allowed = select(channel("cellbound-3d-dev"), "--allow-stale")

    When
    select(channel("cellbound-3d-dev"))

    Then
    allowed.shipments.map(&:name) == ["cellbound-3d-win64-dev", "cellbound-3d-linux64-dev"]
    allowed.stale.map(&:name) == ["cellbound-3d-win64-dev"]
    error = raises(Dev::Cli::DeploySelector::StaleArtifactError)
    error.message == "cellbound-3d-win64-dev (1.2.0+0000aaaa1111) was not packaged from a clean tree at this commit — " \
                     "`dev package` again, or --allow-stale to ship as is"
  end

  test "an artifact packaged from a dirty tree is stale even at the same commit" do
    Given
    stamp("rspock", state: Dev::Lifecycle::GitState.new(sha: CLEAN.sha, dirty: true))

    When
    select(channel("rspock"))

    Then
    raises Dev::Cli::DeploySelector::StaleArtifactError
  end

  test "the selector's flags are the source's: --release and --allow-stale; no --config, no --force" do
    Expect
    Dev::Cli::DeploySelector::FLAGS.map(&:name) == ["--release", "--allow-stale"]
  end
end

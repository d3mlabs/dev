# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_id"
require "dev/deps/brew_repository"
require "dev/deps/brew_scheme"
require "dev/deps/admission"
require "dev/deps/carried_workflows"
require "dev/deps/carry"
require "dev/deps/declaration"
require "dev/deps/declarations"
require "dev/deps/edge"
require "dev/deps/package"
require "dev/deps/package_version"
require "dev/deps/dependency"
require "dev/deps/integration"
require "dev/deps/local_store"
require "dev/deps/locker"
require "dev/deps/lockfile"
require "dev/deps/lockfile_service"
require "dev/deps/lockfile_store"
require "dev/deps/pin_service"
require "dev/deps/registry"
require "pathname"
require "dev/deps/repository"
require "dev/deps/requirement"
require "dev/deps/resolver"
require "dev/deps/scope"
require "dev/deps/scoped_declaration"
require "dev/deps/selection_rule"
require "dev/deps/tap_name"
require "dev/deps/version_scheme"
require "support/recording_ui"
require "tmpdir"

# LockfileService over a real lock on disk, with the resolver, the lockers
# and the integrations as roles: what a lock writes, and how the lock on
# disk stands against the manifest.
# A repository of one universe per name, as a gh universe reports a
# release: every version given, nothing else known.
class OneUniverse < Dev::Deps::Repository
  def initialize(universes)
    @universes = universes
  end

  def find(id)
    versions = @universes.fetch(id.name) { raise Dev::Deps::Repository::PackageNotFoundError, "no package #{id.name}" }
    Dev::Deps::Package.new(id:, versions:)
  end
end

# A scheme for a universe whose versions are labels: Any and an exact
# match satisfy, order as reported.
class ExactOrAnyScheme < Dev::Deps::VersionScheme
  def satisfies?(version, requirement)
    requirement.any? || (requirement.is_a?(Dev::Deps::Requirement::Exact) && requirement.version == version.version)
  end

  def sort(versions)
    versions.dup
  end
end

transform!(RSpock::AST::Transformation)
class Dev::Deps::LockfileServiceTest < Minitest::Test
  include SorbetHelper

  def setup
    @dir = Dir.mktmpdir("dev-lockfile-service-test-")
    @store = Dev::Deps::LockfileStore.new(dir: @dir)
    @resolver = typed_mock(Dev::Deps::Resolver)
    @ui = RecordingUi.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def service(lockers: {}, integrations: {}, carried_workflows: self.carried_workflows)
    Dev::Deps::LockfileService.new(
      store: @store,
      pin_service: Dev::Deps::PinService.new(repositories: { brew: Dev::Deps::BrewRepository.new, xcode: Dev::Deps::Repository.new }, schemes: { brew: Dev::Deps::BrewScheme.new }),
      resolver: @resolver,
      lockers:,
      integrations:,
      kinds: Dev::Deps::Registry.kinds,
      carried_workflows:,
      ui: @ui,
    )
  end

  # A render over an empty store in the test dir: nothing to render for a
  # manifest without a carrying row.
  def carried_workflows
    Dev::Deps::CarriedWorkflows.new(
      project_root: Pathname(@dir), store: Dev::Deps::LocalStore.new(data_root: File.join(@dir, "store")), integrations: {}, ui: @ui,
    )
  end

  def dep(name, integration, group: :project, version: "1.0", hash: nil, source: nil, metadata: {}, rule: nil, admissions: [])
    Dev::Deps::Dependency.new(name:, integration:, group:, version:, hash:, source:, metadata:, rule:, admissions:)
  end

  def needed_by(*integrations)
    integrations.map { |integration| Dev::Deps::Admission::ByNeed.new(integration:) }
  end

  def admitted_by(*ids)
    ids.map { |id| Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.parse(id)) }
  end

  def brew(name, version, source: "homebrew/core@0f1ba9ea", metadata: { "tap" => "homebrew/core" })
    dep(name, :brew, group: :build, version:, source:, metadata:)
  end

  def pip(name, version)
    dep(name, :pip, version:)
  end

  def declared(name, integration: :brew, requirement: nil, tap: "homebrew/core", group: :build)
    coordinate = integration == :brew ? Dev::Deps::TapName.new(name: tap) : nil
    Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(name:, integration:, requirement: Dev::Deps::Requirement.parse(requirement), coordinate:),
      scope: Dev::Deps::Scope.new(group:),
    )
  end

  def versions
    @store.read.pins.to_h { |pin| [pin.name, pin.version] }
  end

  def lock_text
    File.read(File.join(@dir, "deps.lock"))
  end

  # -- lock: the merge into the lock on disk --

  test "lock_all moves every pin to the resolution's, across channels, after refreshing the universes" do
    Given "a lock on disk, and a resolution that moves each pin"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), pip("black", "24.1")]))
    manifest = [declared("cmake"), declared("black", integration: :pip)]
    order = sequence("refresh, then resolve")
    @resolver.expects(:refresh!).with(manifest).in_sequence(order)
    @resolver.expects(:resolve).with(manifest).in_sequence(order).returns([brew("cmake", "4.4.5"), pip("black", "24.2")])

    When "locking all"
    outcome = service.lock_all(manifest)

    Then "the lock written is today's, and the moves are the diff"
    versions == { "cmake" => "4.4.5", "black" => "24.2" }
    outcome.moves.map { |move| [move.id.name, move.from, move.to] } == [["cmake", "4.4.4", "4.4.5"], ["black", "24.1", "24.2"]]
    !outcome.current?
  end

  test "lock_all notes a refresh that failed and resolves against the index as it is" do
    Given "a brew whose update fails"
    manifest = [declared("cmake")]
    @resolver.stubs(:refresh!).with(manifest).raises(Dev::Deps::BrewRepository::IndexRefreshError.new(stderr: "offline\n"))
    @resolver.stubs(:resolve).with(manifest).returns([brew("cmake", "4.4.4")])

    When "locking all"
    outcome = service.lock_all(manifest)

    Then "the warning is noted, and the lock is written"
    @ui.rows == [[:note, "warning: brew update failed (offline) — resolving against the index as it is", 0]]
    outcome.lockfile.pins.map(&:name) == ["cmake"]
  end

  test "lock renders the carried workflows of the whole manifest against the lock written, after the write (dev#1318)" do
    Given "a lock of two pins, a resolution of the one named, and a render that reads the lock on disk when asked"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), brew("jq", "1.7")]))
    manifest = [declared("cmake"), declared("jq")]
    @resolver.stubs(:resolve).with([declared("jq")]).returns([brew("jq", "1.8")])
    carried = typed_mock(Dev::Deps::CarriedWorkflows)
    written = nil
    carried.expects(:render).with { |rows, lockfile| written = [rows, lockfile, versions] }

    When "locking the one"
    service(carried_workflows: carried).lock([declared("jq")], within: manifest)

    Then "the render saw every row of the manifest and the lock as written, the file already holding it"
    written[0] == manifest
    written[1].pins.map { |pin| [pin.name, pin.version] } == [["cmake", "4.4.4"], ["jq", "1.8"]]
    written[2] == { "cmake" => "4.4.4", "jq" => "1.8" }
  end

  test "lock <name> moves the named pin and keeps every other pin the manifest asks for verbatim, whatever its channel" do
    Given "a lock on disk of three pins, and a resolution of the one named"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), brew("jq", "1.7"), pip("black", "24.1")]))
    manifest = [declared("cmake"), declared("jq"), declared("black", integration: :pip)]
    @resolver.stubs(:resolve).with([declared("jq")]).returns([brew("jq", "1.8")])

    When "locking jq"
    outcome = service.lock([declared("jq")], within: manifest)

    Then "jq moves; cmake and black are the lock's, byte for byte; nothing else was resolved"
    versions == { "cmake" => "4.4.4", "jq" => "1.8", "black" => "24.1" }
    outcome.moves.map { |move| [move.id.name, move.from, move.to] } == [["jq", "1.7", "1.8"]]
    @store.read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "cmake")) == brew("cmake", "4.4.4")
  end

  test "lock <name> leaves a changed-but-unnamed declaration's pin alone: the author did not name it" do
    Given "a lock whose cmake no longer satisfies its declaration, and jq named"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "3.9.0"), brew("jq", "1.7")]))
    manifest = [declared("cmake", requirement: "^4.4"), declared("jq")]
    @resolver.stubs(:resolve).with([declared("jq")]).returns([brew("jq", "1.8")])

    When "locking jq"
    service.lock([declared("jq")], within: manifest)

    Then "cmake stays at 3.9.0 (the guard will say it is not locked)"
    versions == { "cmake" => "3.9.0", "jq" => "1.8" }
    service.drift(manifest).unanswered.map(&:name) == ["cmake"]
  end

  test "every lock drops the pins the manifest no longer asks for, and adds the pins it gained" do
    Given "a lock with a pin the manifest dropped, and a manifest with a declaration the lock lacks"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), brew("gone", "0.1")]))
    manifest = [declared("cmake"), declared("ninja")]
    @resolver.stubs(:resolve).with([declared("ninja")]).returns([brew("ninja", "1.12")])

    When "locking ninja"
    outcome = service.lock([declared("ninja")], within: manifest)

    Then "ninja is added, gone is dropped, cmake stays"
    versions == { "cmake" => "4.4.4", "ninja" => "1.12" }
    outcome.moves.map { |move| [move.id.name, move.from, move.to] } == [["ninja", nil, "1.12"], ["gone", "0.1", nil]]
  end

  test "a pin an integration needs is asked for by any declaration of that integration, and moves with a named one" do
    Given "a lock where xcodes is needed by xcode, and Xcode named"
    xcode = dep("Xcode", :xcode, version: "26.1")
    xcodes = dep("xcodes", :brew, group: :build, version: "1.6.1", source: "homebrew/core@0f1ba9ea", metadata: { "tap" => "homebrew/core" }, admissions: needed_by(:xcode))
    @store.write(Dev::Deps::Lockfile.new([xcode, xcodes, brew("cmake", "4.4.4")]))
    manifest = [declared("Xcode", integration: :xcode), declared("cmake")]
    @resolver.stubs(:resolve).with([declared("Xcode", integration: :xcode)]).returns([xcode.with(version: "26.2"), xcodes.with(version: "1.6.2")])

    When "locking Xcode"
    service.lock([declared("Xcode", integration: :xcode)], within: manifest)

    Then "both move; cmake stays; and with xcode gone from the manifest, xcodes would be an orphan"
    versions == { "Xcode" => "26.2", "xcodes" => "1.6.2", "cmake" => "4.4.4" }
    service.drift([declared("cmake")]).orphans.map(&:name) == ["Xcode", "xcodes"]
  end

  # A pin the resolver admitted by walking a row's declared edges — an
  # upstream's export (dev#911), a mod's dependency — is asked for by
  # the admitting row, which the lock records as the pin's admitted_by.
  def ai_flow(version)
    dep("ai-flow", :gh, group: :dev, version:, source: "abc", metadata: { "repo" => "d3mlabs/ai-flow" })
  end

  def cursor_cli
    dep("cursor-cli", :cask, group: :dev, version: nil, metadata: { "cask" => true }, admissions: admitted_by("gh:ai-flow"))
  end

  test "a pin admitted through a row's edges lands with the row, and stays through a lock that moves another row — the row still asks for it" do
    Given "a lock with the row at its old version, and a resolution admitting a pin through it"
    @store.write(Dev::Deps::Lockfile.new([ai_flow("v1.2.1"), brew("cmake", "4.4.4")]))
    manifest = [declared("ai-flow", integration: :gh, group: :dev), declared("cmake")]
    @resolver.stubs(:resolve).with([declared("ai-flow", integration: :gh, group: :dev)]).returns([ai_flow("v1.2.3"), cursor_cli])
    @resolver.stubs(:resolve).with([declared("cmake")]).returns([brew("cmake", "4.5.0")])

    When "locking the row, then the other row"
    service.lock([declared("ai-flow", integration: :gh, group: :dev)], within: manifest)
    landed = versions
    service.lock([declared("cmake")], within: manifest)

    Then "the admitted pin landed and stayed; the lock spells the admitter"
    landed == { "ai-flow" => "v1.2.3", "cursor-cli" => nil, "cmake" => "4.4.4" }
    versions == { "ai-flow" => "v1.2.3", "cursor-cli" => nil, "cmake" => "4.5.0" }
    lock_text.include?("admitted_by:\n    - gh:ai-flow")
  end

  # The real resolver over a universe publishing its exports, into the real
  # lock on disk — the walk from a gh row to the row its release admits,
  # end to end (dev#1009 lived between two unit tests).
  test "a row of a dev-released upstream brings the pins its release exports into the lock, through the resolver and the merge alike" do
    Given "a gh universe whose release carries a brew pin as its export, and a project declaring the row alone"
    carried = Dev::Deps::PackageVersion.carried(version: "1.7.1", digest: nil, source: "homebrew/core@abc123", metadata: { "tap" => "homebrew/core" })
    jq = Dev::Deps::Declaration.new(
      name: "jq", integration: :brew, requirement: Dev::Deps::Requirement::Exact.new(version: "1.7.1"),
      coordinate: Dev::Deps::TapName.new(name: "homebrew/core"),
    )
    release = Dev::Deps::PackageVersion.new(
      version: "v1.1.2", source: "0b19a372", declarations: Dev::Deps::Declarations::Published.new { [Dev::Deps::Edge.new(declaration: jq, carried:)] },
    )
    repositories = { gh: OneUniverse.new("ai-flow" => [release]), brew: Dev::Deps::BrewRepository.new }
    schemes = { gh: ExactOrAnyScheme.new, brew: Dev::Deps::BrewScheme.new }
    resolver = Dev::Deps::Resolver.new(repositories:, schemes:)
    service = Dev::Deps::LockfileService.new(
      store: @store, pin_service: Dev::Deps::PinService.new(repositories:, schemes:), resolver:, lockers: {}, integrations: {}, kinds: {},
      carried_workflows:, ui: @ui,
    )
    row = Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(name: "ai-flow", integration: :gh, requirement: Dev::Deps::Requirement::Exact.new(version: "v1.1.2")),
      scope: Dev::Deps::Scope.new(group: :dev),
    )

    When "locking the row"
    service.lock_all([row])

    Then "the lock holds the row and the pin its release exported, admitted by the row, and the row's requirement still holds against it"
    versions == { "ai-flow" => "v1.1.2", "jq" => "1.7.1" }
    @store.read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "jq")).admissions == admitted_by("gh:ai-flow")
    service.drift([row]).orphans.empty?
  end

  test "an admitted pin its row's re-resolution no longer names is dropped with that move" do
    Given "a lock holding the admitted pin"
    @store.write(Dev::Deps::Lockfile.new([ai_flow("v1.2.3"), cursor_cli, brew("cmake", "4.4.4")]))
    manifest = [declared("ai-flow", integration: :gh, group: :dev), declared("cmake")]
    @resolver.stubs(:resolve).with([declared("ai-flow", integration: :gh, group: :dev)]).returns([ai_flow("v1.3.0")])

    When "the row moves to a version exporting nothing"
    outcome = service.lock([declared("ai-flow", integration: :gh, group: :dev)], within: manifest)

    Then
    versions == { "ai-flow" => "v1.3.0", "cmake" => "4.4.4" }
    outcome.moves.map { |move| [move.id.name, move.from, move.to] } == [["ai-flow", "v1.2.3", "v1.3.0"], ["cursor-cli", nil, nil]]
  end

  test "an admitted pin whose row left the manifest is an orphan, as the row is" do
    Given "a lock holding the row and its admitted pin, and a manifest without the row"
    @store.write(Dev::Deps::Lockfile.new([ai_flow("v1.2.3"), cursor_cli, brew("cmake", "4.4.4")]))

    Expect
    service.drift([declared("cmake")]).orphans.map(&:name) == ["ai-flow", "cursor-cli"]
  end

  test "a re-resolved pin keeps the lock's provenance when nothing else about it changed, so an unmoved pin changes no lock line (ADR-0005)" do
    Given "a lock whose cmake carries a source and a tap commit, and a resolution landing on the same version from today's commit"
    locked = brew("cmake", "4.4.4", source: "homebrew/core@0f1ba9ea", metadata: { "tap" => "homebrew/core", "tap_commit" => "0f1ba9ea" })
    @store.write(Dev::Deps::Lockfile.new([locked]))
    before = lock_text
    today = brew("cmake", "4.4.4", source: "homebrew/core@7d2877eb", metadata: { "tap" => "homebrew/core", "tap_commit" => "7d2877eb" })
    @resolver.stubs(:refresh!)
    @resolver.stubs(:resolve).returns([today])

    When "locking all"
    outcome = service.lock_all([declared("cmake")])

    Then "the lock is byte-identical and current"
    lock_text == before
    outcome.current?
    outcome.moves == []
  end

  test "a re-resolved pin takes today's provenance when anything about it changed: #{description}" do
    Given "a lock, and a resolution that changes one fact"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4", metadata: { "tap" => "homebrew/core", "tap_commit" => "0f1ba9ea" })]))
    today = brew("cmake", version, source: "homebrew/core@7d2877eb", metadata: { "tap" => "homebrew/core", "tap_commit" => "7d2877eb" }.merge(extra))
    @resolver.stubs(:refresh!)
    @resolver.stubs(:resolve).returns([today])

    When "locking all"
    service.lock_all([declared("cmake")])

    Then "the pin is today's, source and commit included"
    @store.read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "cmake")) == today

    Where
    description      | version | extra
    "the version"    | "4.4.5" | {}
    "a metadata key" | "4.4.4" | { "format" => "bottle" }
  end

  test "a pin the lock recorded no source for gains today's when re-resolved unmoved" do
    Given "a lock written before sources were recorded"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4", source: nil, metadata: { "tap" => "homebrew/core" })]))
    @resolver.stubs(:refresh!)
    @resolver.stubs(:resolve).returns([brew("cmake", "4.4.4")])

    When "locking all"
    outcome = service.lock_all([declared("cmake")])

    Then "no move, but the lock changed: it gained the source"
    outcome.moves == []
    !outcome.current?
    @store.read.pin(Dev::Deps::PackageId.new(integration: :brew, name: "cmake")).source == "homebrew/core@0f1ba9ea"
  end

  test "a move carries the rule that chose its version" do
    Given "a resolution whose pin carries a rule"
    rule = Dev::Deps::SelectionRule::Greatest.new(beside: [], passed_over: [])
    @resolver.stubs(:refresh!)
    @resolver.stubs(:resolve).returns([dep("ai-flow", :gh, version: "1.4.0", rule:)])

    When "locking all"
    outcome = service.lock_all([declared("ai-flow", integration: :gh)])

    Then
    outcome.moves.map(&:rule) == [rule]
  end

  test "a repository that cannot answer fails the lock, and the lock on disk is untouched" do
    Given "a resolution the registry refuses"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4")]))
    before = lock_text
    @resolver.stubs(:resolve).raises(Dev::Deps::Repository::PackageNotFoundError, "no package cmake")

    When "locking cmake"
    service.lock([declared("cmake")], within: [declared("cmake")])

    Then
    raises Dev::Deps::Repository::PackageNotFoundError
    lock_text == before
  end

  # -- inside one lock: interpreters, lockers, the integrations' say --

  test "lock installs the interpreters among the declarations before any locker runs, and the locker sees the lock with them pinned" do
    Given "a manifest with a ruby range and a gem; brew installs the interpreter; bundler locks the gem"
    ruby = declared("ruby", integration: :ruby, requirement: "^4.0")
    rake = declared("rake", integration: :bundler)
    ruby_pin = dep("ruby", :ruby, version: "4.0.9", source: "d3mlabs/tap@0f1")
    rake_pin = dep("rake", :bundler, version: "13.3")
    brew = typed_mock(Dev::Deps::Integration)
    locker = typed_mock(Dev::Deps::Locker)
    order = sequence("install the interpreter, then lock")
    @resolver.stubs(:resolve).with([ruby]).returns([ruby_pin])
    @resolver.stubs(:resolve).with([ruby, rake]).returns([ruby_pin, rake_pin])
    brew.expects(:install_all).with([ruby_pin]).in_sequence(order)
    locker.expects(:lock).with([rake], floating: ["rake"], lockfile: Dev::Deps::Lockfile.new([ruby_pin])).in_sequence(order)
    brew.expects(:lock).with(Dev::Deps::Lockfile.new([ruby_pin, rake_pin])).returns(Dev::Deps::Lockfile.new([ruby_pin, rake_pin]))

    When "locking all"
    service(lockers: { bundler: locker }, integrations: { brew: brew, ruby: brew }).lock([ruby, rake], within: [ruby, rake])

    Then "the install spoke in its own frame"
    @ui.rows == [[:frame, "ruby: 1 pin", 0]]
    versions == { "ruby" => "4.0.9", "rake" => "13.3" }
  end

  test "lock <name> installs the kept Ruby, not today's, so the locker solves under the version the lock keeps" do
    Given "a lock pinning Ruby 4.0.6, and rake named"
    ruby = declared("ruby", integration: :ruby, requirement: "^4.0")
    rake = declared("rake", integration: :bundler)
    kept = dep("ruby", :ruby, version: "4.0.6", source: "d3mlabs/tap@0f1")
    @store.write(Dev::Deps::Lockfile.new([kept, dep("rake", :bundler, version: "13.2")]))
    brew = typed_mock(Dev::Deps::Integration)
    locker = typed_mock(Dev::Deps::Locker)
    brew.stubs(:lock).returns(Dev::Deps::Lockfile.new([kept, dep("rake", :bundler, version: "13.3")]))

    When "locking rake"
    service(lockers: { bundler: locker }, integrations: { brew: brew, ruby: brew }).lock([rake], within: [ruby, rake])

    Then "nothing was resolved for the interpreter; the lock's Ruby installed; the locker floated rake alone under it"
    1 * @resolver.resolve([rake]) >> [dep("rake", :bundler, version: "13.3")]
    1 * brew.install_all([kept])
    1 * locker.lock([rake], floating: ["rake"], lockfile: Dev::Deps::Lockfile.new([kept, dep("rake", :bundler, version: "13.2")]))
    versions == { "ruby" => "4.0.6", "rake" => "13.3" }
  end

  test "lock installs nothing when the manifest declares no interpreter, and a locker floats nothing of its own when none is named" do
    Given "a gem and a formula; cmake named"
    rake = declared("rake", integration: :bundler)
    cmake = declared("cmake")
    @store.write(Dev::Deps::Lockfile.new([dep("rake", :bundler, version: "13.2"), brew("cmake", "4.4.4")]))
    brew = typed_mock(Dev::Deps::Integration)
    locker = typed_mock(Dev::Deps::Locker)
    brew.stubs(:lock).returns(Dev::Deps::Lockfile.new([dep("rake", :bundler, version: "13.2"), brew("cmake", "4.4.5")]))

    When "locking cmake"
    service(lockers: { bundler: locker }, integrations: { brew: brew, ruby: brew }).lock([cmake], within: [rake, cmake])

    Then
    1 * @resolver.resolve([cmake]) >> [brew("cmake", "4.4.5")]
    0 * brew.install_all(anything)
    1 * locker.lock([rake], floating: [], lockfile: anything)
    @ui.rows == []
  end

  test "each integration has its say in the lock once, aliased types through their one instance, before the write" do
    Given "two integrations, one instance under two keys"
    brew = typed_mock(Dev::Deps::Integration)
    image = typed_mock(Dev::Deps::Integration)
    @resolver.stubs(:refresh!)
    @resolver.stubs(:resolve).returns([brew("cmake", "4.4.4")])

    When "locking all"
    outcome = service(integrations: { brew: brew, ruby: brew, image: image }).lock_all([declared("cmake")])

    Then "the lock written is what the last integration handed back"
    1 * brew.lock(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4")])) >> Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), dep("extra", :brew)])
    1 * image.lock(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), dep("extra", :brew)])) >> Dev::Deps::Lockfile.new([brew("cmake", "4.4.5")])
    versions == { "cmake" => "4.4.5" }
    outcome.lockfile == Dev::Deps::Lockfile.new([brew("cmake", "4.4.5")])
  end

  # -- drift: the lock on disk against the manifest --

  test "drift is the manifest's declarations the lock does not answer, and the lock's pins the manifest no longer asks for" do
    Given "a lock answering some of a manifest, with a pin the manifest dropped and a need of a declared integration"
    @store.write(Dev::Deps::Lockfile.new([
      brew("cmake", "4.4.4"), brew("gone", "1.0"),
      dep("xcodes", :brew, group: :build, version: "1.6.2", source: "homebrew/core@0f1ba9ea", metadata: { "tap" => "homebrew/core" }, admissions: needed_by(:xcode)),
      dep("Xcode", :xcode, group: :build, version: "26.1"),
    ]))
    manifest = [declared("cmake"), declared("ninja"), declared("Xcode", integration: :xcode)]

    When "reading the drift"
    drift = service.drift(manifest)

    Then "ninja is unanswered; gone is an orphan; xcodes is asked for by Xcode"
    drift.locked
    drift.unanswered.map(&:name) == ["ninja"]
    drift.orphans.map(&:name) == ["gone"]
    !drift.none?
  end

  test "drift carries what each locker's tool-owned files say is out of step, asked over that integration's declarations — none here, a gem target needing no gem row (dev#941)" do
    Given "a lock answering its manifest, and a bundler locker whose gemspec is behind"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4")]))
    locker = typed_mock(Dev::Deps::Locker)

    When
    drift = service(lockers: { bundler: locker }).drift([declared("cmake")])

    Then
    1 * locker.stale([]) >> ["rspock.gemspec"]
    drift.stale == ["rspock.gemspec"]
    drift.unanswered == []
    drift.orphans == []
    !drift.none?
  end

  test "drift is none when every declaration is answered and every pin asked for, and every declaration when nothing was ever locked" do
    Given "a lock answering its manifest, and a directory never locked"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4")]))
    never_locked = Dev::Deps::LockfileService.new(
      ui: RecordingUi.new, store: Dev::Deps::LockfileStore.new(dir: Dir.mktmpdir("never-locked-", @dir)),
      pin_service: Dev::Deps::PinService.new(repositories: {}, schemes: {}), resolver: @resolver, lockers: {}, integrations: {}, kinds: {},
      carried_workflows:,
    )

    Expect
    service.drift([declared("cmake")]).none?
    service.drift([declared("cmake")]).locked
    !never_locked.drift([declared("cmake")]).locked
    never_locked.drift([declared("cmake")]).unanswered.map(&:name) == ["cmake"]
    never_locked.drift([declared("cmake")]).orphans == []
  end

  test "drift reads a declaration the lock answers at another version as unanswered" do
    Given "a lock whose cmake no longer satisfies the manifest"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "3.9.0")]))

    Expect
    service.drift([declared("cmake", requirement: "^4.4")]).unanswered.map(&:name) == ["cmake"]
    service.drift([declared("cmake", requirement: "^3.9")]).none?
  end

  test "drift reads a pin's group as written: `group: app` answers a declaration in `group :app` and not an ungrouped one, so a lock written before the root group was `project` has every root pin unanswered" do
    Given "a lock whose jq is in `app`"
    File.write(File.join(@dir, "deps.lock"), <<~YAML)
      brew:
        jq: { group: app, version: "1.7", source: homebrew/core@0f1ba9ea, tap: homebrew/core }
    YAML

    Expect "`app` is an ordinary group: the pin answers its own group's declaration, never the root's"
    service.drift([declared("jq", group: :app)]).none?
    service.drift([declared("jq", group: Dev::Deps::Scope::ROOT_GROUP)]).unanswered.map(&:name) == ["jq"]
    service.drift([declared("jq", group: Dev::Deps::Scope::ROOT_GROUP)]).orphans == []
  end
end

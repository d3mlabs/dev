# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/brew_scheme"
require "dev/deps/declaration"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_service"
require "dev/deps/lockfile_store"
require "dev/deps/pin_service"
require "dev/deps/requirement"
require "dev/deps/scope"
require "dev/deps/scoped_declaration"
require "dev/deps/unlock_set"
require "tmpdir"

# LockfileService over a real lock on disk: the re-lock and the manifest's
# conformance.
transform!(RSpock::AST::Transformation)
class Dev::Deps::LockfileServiceTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("dev-lockfile-service-test-")
    @store = Dev::Deps::LockfileStore.new(dir: @dir)
    @service = Dev::Deps::LockfileService.new(store: @store)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def dep(name, integration, group: :app, version: "1.0", hash: nil, source: nil, metadata: {})
    Dev::Deps::Dependency.new(name:, integration:, group:, version:, hash:, source:, metadata:)
  end

  test "a re-lock reads deps.lock beside a retired build-deps.lock, which read refuses, so it can run" do
    Given "a deps.lock beside a retired build-deps.lock"
    File.write(File.join(@dir, "deps.lock"), "cmake:\n  boost: { group: app, version: '1.90.0' }\n")
    File.write(File.join(@dir, "build-deps.lock"), "brew:\n  cmake: { group: build, version: '3.31' }\n")

    When "re-locking"
    outcome = @service.relock(declarations: [], resolved: [], unlock: Dev::Deps::UnlockSet.all, match:)

    Then "the re-lock started from deps.lock's pins alone"
    outcome.previous.pins.map(&:name) == ["boost"]
  end

  test "relock carries the lock on disk through the re-lock rule and writes nothing: the caller writes the lock it is handed" do
    Given "a lock on disk, and a subset re-lock that resolves its one pin to another version"
    on_disk = Dev::Deps::Lockfile.new([brew("cmake", "4.4.4"), brew("jq", "1.7")])
    @store.write(on_disk)
    resolved = [brew("cmake", "4.4.5"), brew("jq", "1.8")]

    When "re-locking cmake alone"
    outcome = @service.relock(
      declarations: [declared("cmake"), declared("jq")], resolved:, unlock: Dev::Deps::UnlockSet.new(names: ["cmake"]), match:,
    )

    Then "cmake moves, jq is kept from the lock on disk, and the file is as it was until written"
    outcome.previous == on_disk
    outcome.lockfile.pins.map(&:version) == ["4.4.5", "1.7"]
    outcome.moved.map(&:name) == ["cmake"]
    outcome.kept.map(&:name) == ["jq"]
    @store.read == on_disk
  end

  test "drift is the manifest's declarations the lock does not answer, and the lock's pins the manifest no longer asks for" do
    Given "a lock answering one declaration, holding one pin nobody asks for and one an integration needs"
    @store.write(Dev::Deps::Lockfile.new([
      brew("cmake", "4.4.4"),
      brew("ninja", "1.12"),
      brew("xcodes", "1.6.2", metadata: { "tap" => "homebrew/core", Dev::Deps::Dependency::NEEDED_BY => ["xcode"] }),
      dep("Xcode", :xcode, group: :build, version: "26.1"),
    ]))
    declarations = [declared("cmake"), declared("jq"), declared("Xcode", integration: :xcode)]

    When
    drift = @service.drift(declarations:, match:)

    Then "jq is unanswered, ninja is an orphan, xcodes is accounted for by the xcode declaration that needs it"
    drift.unanswered.map(&:name) == ["jq"]
    drift.orphans.map(&:name) == ["ninja"]
    !drift.none?
  end

  test "drift is none when every declaration is answered and every pin asked for, and every declaration when nothing was ever locked" do
    Given "a lock answering its manifest, and a directory never locked"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "4.4.4")]))
    never_locked = Dev::Deps::LockfileService.new(store: Dev::Deps::LockfileStore.new(dir: Dir.mktmpdir("never-locked-")))

    Expect
    @service.drift(declarations: [declared("cmake")], match:).none?
    @service.drift(declarations: [declared("cmake")], match:).locked
    !never_locked.drift(declarations: [declared("cmake")], match:).locked
    never_locked.drift(declarations: [declared("cmake")], match:).unanswered.map(&:name) == ["cmake"]
    never_locked.drift(declarations: [declared("cmake")], match:).orphans == []
  end

  test "drift reads a declaration the lock answers at another version as unanswered" do
    Given "a lock whose cmake no longer satisfies the manifest"
    @store.write(Dev::Deps::Lockfile.new([brew("cmake", "3.9.0")]))

    Expect
    @service.drift(declarations: [declared("cmake", requirement: "^4.4")], match:).unanswered.map(&:name) == ["cmake"]
  end

  private

  def brew(name, version, metadata: { "tap" => "homebrew/core" })
    dep(name, :brew, group: :build, version:, source: "homebrew/core@0f1ba9ea", metadata:)
  end

  def declared(name, integration: :brew, requirement: nil, source: "homebrew/core", group: :build)
    source = nil unless integration == :brew
    Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(name:, integration:, requirement: Dev::Deps::Requirement.parse(requirement), source:),
      scope: Dev::Deps::Scope.new(group:),
    )
  end

  def match
    Dev::Deps::PinService.new(schemes: { brew: Dev::Deps::BrewScheme.new })
  end
end

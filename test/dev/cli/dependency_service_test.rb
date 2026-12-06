# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/dependency_service"
require "dev/deps/brew_repository"
require "dev/deps/brew_scheme"
require "dev/deps/dependency"
require "dev/deps/install_stamp"
require "dev/deps/lockfile"
require "dev/deps/dependency_manifest_store"
require "dev/deps/lockfile_service"
require "dev/deps/lockfile_store"
require "dev/deps/pin_service"
require "dev/deps/resolver"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# DependencyService over a real project directory: a manifest, the lock
# written from it, and the per-machine stamp, each present or not.
transform!(RSpock::AST::Transformation)
class Dev::Cli::DependencyServiceTest < Minitest::Test
  include SorbetHelper

  MANIFEST = <<~RUBY
    Dev::Deps.define do
      group :build do
        brew "cmake"
      end
    end
  RUBY

  def setup
    @dir = Pathname(Dir.mktmpdir("dev-dependency-service-test-"))
    @project = @dir / "project"
    FileUtils.mkdir_p(@project)
    @old_stderr = $stderr
    $stderr = StringIO.new
  end

  def teardown
    $stderr = @old_stderr
    FileUtils.rm_rf(@dir)
  end

  def declare(text = MANIFEST)
    (@project / "dependencies.rb").write(text)
  end

  def lock(*names)
    lockfile_store.write(Dev::Deps::Lockfile.new(names.map do |name|
      Dev::Deps::Dependency.new(name:, integration: :brew, group: :build, version: "4.4.4", hash: nil, source: "homebrew/core@0f1", metadata: {})
    end))
  end

  def lockfile_store
    Dev::Deps::LockfileStore.new(dir: @project)
  end

  def install_stamp
    Dev::Deps::InstallStamp.new(project_root: @project, state_dir: @dir / "state")
  end

  # The real lock service over the project's lock, for the questions the
  # guard asks of it; nothing here resolves.
  def lockfile_service
    Dev::Deps::LockfileService.new(
      ui: RecordingUi.new, store: lockfile_store,
      pin_service: Dev::Deps::PinService.new(repositories: { brew: Dev::Deps::BrewRepository.new }, schemes: { brew: Dev::Deps::BrewScheme.new }),
      resolver: typed_mock(Dev::Deps::Resolver),
      lockers: {},
      integrations: {},
    )
  end

  def service(env: "dev", lockfile_service: self.lockfile_service, ui: RecordingUi.new)
    Dev::Cli::DependencyService.new(
      ui:,
      manifest_store: Dev::Deps::DependencyManifestStore.new(dir: @project),
      lockfile_service:,
      install_stamp:,
      env:,
    )
  end

  # A manifest still spelling a mod's variant with the retired ficsit
  # `target:` keyword, read as `targets:` with a note.
  RETIRED_KEYWORD_MANIFEST = <<~RUBY
    Dev::Deps.define do
      ficsit "SML", version: "^3.12.0", target: "LinuxServer"
    end
  RUBY

  RETIRED_KEYWORD_NOTE = "deprecated: target: \"LinuxServer\" is retired — ficsit \"SML\" reads it as targets: [\"SML-server-linux64\"]; " \
    "say that on the row"

  def outcome
    @outcome ||= Dev::Deps::LockfileService::Outcome.new(lockfile: Dev::Deps::Lockfile::EMPTY, previous: Dev::Deps::Lockfile::EMPTY)
  end

  test "lock reads the manifest and locks the named declarations among all of them" do
    Given "a manifest declaring cmake and ninja, and the lock service"
    declare(MANIFEST.sub('brew "cmake"', "brew \"cmake\"\n    brew \"ninja\""))
    lock_service = typed_mock(Dev::Deps::LockfileService)
    declarations = Dev::Deps::DependencyManifestStore.new(dir: @project).read.declarations

    When "locking ninja"
    answer = service(lockfile_service: lock_service).lock(["ninja"])

    Then "the lock service locks ninja's declaration within both"
    1 * lock_service.lock(declarations.select { |decl| decl.name == "ninja" }, within: declarations) >> outcome
    answer.equal?(outcome)
  end

  test "lock refuses a name the manifest does not declare, listing the names it does, and locks nothing" do
    Given
    declare
    lock_service = typed_mock(Dev::Deps::LockfileService)

    When "locking a name the manifest lacks"
    error = assert_raises(Dev::Cli::DependencyService::UnknownDeclarationError) { service(lockfile_service: lock_service).lock(["ninja"]) }

    Then
    error.message == "dependencies.rb declares no ninja — its declarations are: cmake"
    0 * lock_service.lock(anything, within: anything)
  end

  test "lock_all locks every declaration" do
    Given
    declare
    lock_service = typed_mock(Dev::Deps::LockfileService)
    declarations = Dev::Deps::DependencyManifestStore.new(dir: @project).read.declarations

    When "locking all"
    answer = service(lockfile_service: lock_service).lock_all

    Then
    1 * lock_service.lock_all(declarations) >> outcome
    answer.equal?(outcome)
  end

  test "lock_all notes each retired keyword the manifest still uses, naming its replacement — the dev deps update note" do
    Given "a manifest on the retired ficsit target:, and the lock service"
    declare(RETIRED_KEYWORD_MANIFEST)
    lock_service = typed_mock(Dev::Deps::LockfileService)
    ui = RecordingUi.new

    When "locking all"
    service(lockfile_service: lock_service, ui:).lock_all

    Then "the manifest locks, read as targets:, and the note is told once through the Ui"
    1 * lock_service.lock_all(anything) >> outcome
    ui.rows == [[:note, RETIRED_KEYWORD_NOTE, 0]]
  end

  test "the guard notes the manifest's retired keywords at load, before any command, and they are no drift" do
    Given "a manifest on the retired ficsit target:, never locked"
    declare(RETIRED_KEYWORD_MANIFEST)
    ui = RecordingUi.new

    When
    messages = service(ui:).messages

    Then "the lock question is answered as before; the deprecation is a note, not a message"
    messages == ["dependencies.rb has never been locked — run dev deps update"]
    ui.rows == [[:note, RETIRED_KEYWORD_NOTE, 0]]
  end

  test "a current manifest has nothing deprecated to note at load" do
    Given
    declare
    ui = RecordingUi.new

    When
    service(ui:).messages

    Then
    ui.rows == []
  end

  test "lock and lock_all without a manifest raise ManifestNotFoundError: a project without one has nothing to lock" do
    Given "no dependencies.rb"
    lock_service = typed_mock(Dev::Deps::LockfileService)

    Expect
    assert_raises(Dev::Deps::ManifestNotFoundError) { service(lockfile_service: lock_service).lock(["cmake"]) }.message.include?("dependencies.rb")
    assert_raises(Dev::Deps::ManifestNotFoundError) { service(lockfile_service: lock_service).lock_all }.message.include?("dependencies.rb")
  end

  test "lock_all notes a gh row still saying build: :none on the same channel, once, beside a row on the current grammar" do
    Given "a manifest with a gh row still saying build: :none beside one on the current grammar, and the lock service"
    declare(<<~RUBY)
      Dev::Deps.define do
        group :build do
          gh "json", github: "nlohmann/json", tag: "v3.11.3", build: :none
          gh "fmt", github: "fmtlib/fmt", tag: "11.0.0"
        end
      end
    RUBY
    lock_service = typed_mock(Dev::Deps::LockfileService)
    ui = RecordingUi.new

    When "locking all"
    service(lockfile_service: lock_service, ui:).lock_all

    Then "the one row is named with its replacement, through the Ui"
    1 * lock_service.lock_all(anything) >> outcome
    ui.rows.size == 1
    ui.rows[0][0] == :note
    ui.rows[0][1].start_with?('deprecated: gh "json" says build: :none')
    ui.rows[0][1].include?("drop build:")
  end

  test "a project whose lock answers its manifest and was installed has no messages, and guard! is silent" do
    Given
    declare
    lock("cmake")
    install_stamp.record!

    When
    service.guard!

    Then
    service.messages == []
    $stderr.string.empty?
  end

  test "a project without a manifest declares nothing: no messages, locked or not" do
    Expect
    service.messages == []
  end

  test "a manifest that declares and was never locked is told so; with no lock there is nothing to install yet" do
    Given
    declare

    Expect
    service.messages == ["dependencies.rb has never been locked — run dev deps update"]
  end

  test "a lock that no longer answers its manifest names what is not locked and what is no longer declared" do
    Given "a manifest that gained ninja and lost jq since the lock was written"
    declare(MANIFEST.sub('brew "cmake"', "brew \"cmake\"\n    brew \"ninja\""))
    lock("cmake", "jq")
    install_stamp.record!

    Expect
    service.messages == ["deps.lock no longer answers dependencies.rb (not locked: ninja; no longer declared: jq) — run dev deps update"]
  end

  test "a lock written before the root group was `project` no longer answers its manifest: every root pin reads `app` against a declaration saying `project`, and the fix named is dev deps update" do
    Given "a manifest with an ungrouped formula, and the lock a dev before the rename wrote for it"
    declare("Dev::Deps.define { brew \"jq\" }\n")
    (@project / "deps.lock").write(<<~YAML)
      brew:
        jq: { group: app, version: "1.7", source: homebrew/core@0f1 }
    YAML
    install_stamp.record!

    Expect "the root pin is not locked — `app` is an ordinary group now, not the root's former name"
    service.messages == ["deps.lock no longer answers dependencies.rb (not locked: jq) — run dev deps update"]
  end

  test "a manifest that cannot be read is reported, not raised: the guard runs before every command" do
    Given "a manifest in a grammar dev no longer reads"
    declare(MANIFEST.sub('brew "cmake"', 'brew "cmake", "~> 4.4"'))

    When
    messages = service.messages

    Then
    messages.size == 1
    messages.fetch(0).start_with?("dependencies.rb cannot be read (~> 4.4 → ^4.4: ~> is bundler's operator;")
    messages.fetch(0).end_with?(" — fix it, then run dev deps update")
  end

  test "a manifest that does not parse is reported the same way" do
    Given
    declare("Dev::Deps.define do\n  brew \"cmake\"\n")

    Expect
    service.messages.fetch(0).start_with?("dependencies.rb cannot be read (")
  end

  test "a lock changed since the last install is told so, after the manifest it still answers" do
    Given
    declare
    lock("cmake")
    install_stamp.record!
    lockfile_store.write(Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.5", hash: nil, source: "homebrew/core@0f2", metadata: {}),
    ]))

    Expect
    service.messages == ["lockfiles changed since the last install — run dev up"]
  end

  test "guard! warns on a workstation and lets the command run, oldest layer first" do
    Given "a lock that answers another manifest, never installed, outside CI"
    declare
    lock("jq")

    When "guarding"
    service(env: "dev").guard!

    Then "each message is a warning, not an error"
    $stderr.string == <<~WARNINGS
      dev: warning: deps.lock no longer answers dependencies.rb (not locked: cmake; no longer declared: jq) — run dev deps update
      dev: warning: dependencies have never been installed on this machine — run dev up
    WARNINGS
  end

  test "guard! raises StaleDependencyStateError in CI" do
    Given "a stale state in CI, where drift is a pipeline bug"
    declare

    When "guarding"
    service(env: "ci").guard!

    Then
    raises Dev::Cli::DependencyService::StaleDependencyStateError
  end

  # dev#831: `dev up` on a lock behind the manifest installed the stale lock
  # and failed later at the target bind, with a remedy aimed at dev.yml.
  test "guard! for the install itself skips the stale-install question — that is what the install fixes — and still asks whether the lock answers the manifest" do
    Given "a lock that answers another manifest, never installed, in CI"
    declare
    lock("jq")

    When "guarding before the install"
    service(env: "ci").guard!(installing: true)

    Then "the lock's drift is the error; the install's is not mentioned"
    error = raises Dev::Cli::DependencyService::StaleDependencyStateError
    error.message.include?("deps.lock no longer answers dependencies.rb (not locked: cmake; no longer declared: jq) — run dev deps update")
    !error.message.include?("never been installed")
  end

  test "guard! for the install itself is silent when the lock answers the manifest, installed or not" do
    Given "a locked project that was never installed on this machine"
    declare
    lock("cmake")

    When "guarding before the install, in CI"
    service(env: "ci").guard!(installing: true)

    Then
    $stderr.string.empty?
  end

  test "installed! records the installed stamp and sweeps the stamps of checkouts that are gone (dev#529)" do
    Given "a locked project, and the stamp of a checkout that is gone"
    declare
    lock("cmake")
    gone = @dir / "gone"
    FileUtils.mkdir_p(gone)
    Dev::Deps::LockfileStore.new(dir: gone).write(Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "jq", integration: :brew, group: :build, version: "1.8", hash: nil, metadata: {}),
    ]))
    gone_stamp = Dev::Deps::InstallStamp.new(project_root: gone, state_dir: @dir / "state")
    gone_stamp.record!
    FileUtils.rm_rf(gone)

    When "recording the install"
    service.installed!

    Then "this checkout's stamp is written and the orphan swept"
    install_stamp.current?
    !gone_stamp.path.exist?
    service.messages == []
  end

  test "the no-project service has nothing to guard, report, or stamp" do
    Given "the null service for runs outside any project"
    service = Dev::Cli::NoProjectDependencyService.new

    When "running both lifecycle calls"
    service.guard!
    service.installed!

    Then "no messages, no warnings, no raise"
    service.messages == []
    $stderr.string.empty?
  end
end

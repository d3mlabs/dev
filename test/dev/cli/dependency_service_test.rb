# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/dependency_service"
require "dev/cli/lifecycle_fault"
require "dev/deps/brew_repository"
require "dev/deps/brew_scheme"
require "dev/deps/carried_workflows"
require "dev/deps/dependency"
require "dev/deps/install_stamp"
require "dev/deps/local_store"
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
      kinds: {},
      carried_workflows:,
    )
  end

  # A render over an empty store in the test dir: the manifest here has
  # no carrying row.
  def carried_workflows
    Dev::Deps::CarriedWorkflows.new(
      project_root: @project, store: Dev::Deps::LocalStore.new(data_root: (@dir / "store").to_s), integrations: {}, ui: RecordingUi.new,
    )
  end

  def service(env: "dev", lockfile_service: self.lockfile_service, lifecycle_fault: nil)
    Dev::Cli::DependencyService.new(
      manifest_store: Dev::Deps::DependencyManifestStore.new(dir: @project),
      lockfile_service:,
      install_stamp:,
      env:,
      lifecycle_fault:,
    )
  end

  test "a lock under a targets: this dev cannot read is refused naming the fault — the Gemfile and the gemspecs are written from the targets, and a render without them would turn a gem repository into an app's (dev#941): #{how}" do
    Given "a manifest, and the loader's fault over dev.yml's targets:"
    declare
    fault = Dev::Cli::LifecycleFault.new(refusal: ArgumentError.new(%(target "ast_transform": a target name is lower-case alphanumeric segments joined by single dashes)), verbs: ["build"])
    lock_service = typed_mock(Dev::Deps::LockfileService)

    When "locking"
    ask.call(service(lockfile_service: lock_service, lifecycle_fault: fault))

    Then "the refusal names the fault and the way out, and nothing is locked"
    error = raises(Dev::Cli::DependencyService::UnreadableTargetsError)
    0 * lock_service.lock(anything, within: anything)
    0 * lock_service.lock_all(anything)
    error.message == %(dev deps update writes the Gemfile and the gemspecs from dev.yml's targets:, which this dev cannot read — target "ast_transform": a target name is lower-case alphanumeric segments joined by single dashes — fix the declaration, or upgrade dev to the one it was written for)

    Where
    how        | ask
    "every"    | ->(service) { service.lock_all }
    "by name"  | ->(service) { service.lock(["cmake"]) }
  end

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

  test "lock and lock_all without a manifest raise ManifestNotFoundError: a project without one has nothing to lock" do
    Given "no dependencies.rb"
    lock_service = typed_mock(Dev::Deps::LockfileService)

    Expect
    assert_raises(Dev::Deps::ManifestNotFoundError) { service(lockfile_service: lock_service).lock(["cmake"]) }.message.include?("dependencies.rb")
    assert_raises(Dev::Deps::ManifestNotFoundError) { service(lockfile_service: lock_service).lock_all }.message.include?("dependencies.rb")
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

  # A locker whose tool-owned files are out of step.
  class StaleLocker < Dev::Deps::Locker
    def initialize(stale)
      super()
      @stale = stale
    end

    def stale(_declarations)
      @stale
    end
  end

  test "a gem target's gemspec out of step with what dev deps update would write is named, alone or beside the lock's own drift (dev#941): #{what}" do
    Given
    declare
    lock(*locked)
    install_stamp.record!
    with_stale = Dev::Deps::LockfileService.new(
      ui: RecordingUi.new, store: lockfile_store,
      pin_service: Dev::Deps::PinService.new(repositories: { brew: Dev::Deps::BrewRepository.new }, schemes: { brew: Dev::Deps::BrewScheme.new }),
      resolver: typed_mock(Dev::Deps::Resolver),
      lockers: { bundler: StaleLocker.new(["rspock.gemspec", "gems/b/b.gemspec"]) },
      integrations: {},
      kinds: {},
      carried_workflows:,
    )

    Expect
    service(lockfile_service: with_stale).messages == [message]

    Where
    what                  | locked | message
    "the gemspec alone"   | ["cmake"] | "rspock.gemspec, gems/b/b.gemspec: the dev regions are out of step with dependencies.rb and dev.yml — run dev deps update"
    "beside the lock's"   | ["jq"]    | "deps.lock no longer answers dependencies.rb (not locked: cmake; no longer declared: jq; out of step: rspock.gemspec, gems/b/b.gemspec) — run dev deps update"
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

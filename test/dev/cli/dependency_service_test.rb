# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/dependency_service"
require "dev/deps/brew_scheme"
require "dev/deps/dependency"
require "dev/deps/install_stamp"
require "dev/deps/lockfile"
require "dev/deps/dependency_manifest_store"
require "dev/deps/lockfile_service"
require "dev/deps/lockfile_store"
require "dev/deps/pin_service"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# DependencyService over a real project directory: a manifest, the lock
# written from it, and the per-machine stamp, each present or not.
transform!(RSpock::AST::Transformation)
class Dev::Cli::DependencyServiceTest < Minitest::Test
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

  def service(env: "dev")
    Dev::Cli::DependencyService.new(
      manifest_store: Dev::Deps::DependencyManifestStore.new(dir: @project),
      lockfile_service: Dev::Deps::LockfileService.new(store: lockfile_store),
      match: Dev::Deps::PinService.new(schemes: { brew: Dev::Deps::BrewScheme.new }),
      install_stamp:,
      env:,
    )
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

  test "lock! records the installed stamp and sweeps the stamps of checkouts that are gone (dev#529)" do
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

    When "locking"
    service.lock!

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
    service.lock!

    Then "no messages, no warnings, no raise"
    service.messages == []
    $stderr.string.empty?
  end
end

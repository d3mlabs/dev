# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "tmpdir"
require "dev/cli/role_archive_loader"
require "dev/deps/dependency"
require "dev/deps/gh_integration"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/fleet/locked_roles"
require "dev/fleet/no_lock_roles"
require "dev/fleet/pinned_project"
require "dev/runner_role"

# The lock's roles end to end: a real lock in a temp checkout, a real
# store in a temp data root with the archive published as the gh
# integration would, and the real archive grammar.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::LockedRolesTest < Minitest::Test
  REVIEWER = Dev::RunnerRole::Address.parse("ai-flow:reviewer")
  REVIEWER_YML = <<~YAML
    labels: [ai-ask, ai-edit]
    confined: true
  YAML

  def setup
    @root = Pathname(Dir.mktmpdir("locked-roles-"))
    (@root / "project").mkpath
    @lock_store = Dev::Deps::LockfileStore.new(dir: (@root / "project").to_s)
    @store = Dev::Deps::LocalStore.new(data_root: (@root / "data").to_s, job: nil)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def gh_pin(name: "ai-flow", version: "v1.3.0", repo: "d3mlabs/ai-flow")
    Dev::Deps::Dependency.new(name: name, integration: :gh, group: :project, version: version, hash: nil, metadata: { "repo" => repo })
  end

  def lock(*pins)
    @lock_store.write(Dev::Deps::Lockfile.new(pins))
  end

  def publish(pin, files)
    @store.publish_tree(Dev::Deps::GhIntegration.tree_key(pin)) do |staging|
      files.each { |name, text| (staging / name).write(text) }
      staging
    end
  end

  def roles
    Dev::Fleet::LockedRoles.new(lock_store: @lock_store, store: @store, reader: Dev::Cli::RoleArchiveLoader.new)
  end

  test "a role is read from the pin the address names, in the tree the store holds for it" do
    Given "a lock pinning ai-flow at v1.3.0, its archive installed"
    lock(gh_pin(name: "other", repo: "d3mlabs/other"), gh_pin)
    publish(gh_pin, "reviewer.yml" => REVIEWER_YML)

    When
    read = roles.read(REVIEWER)

    Then
    read.address == Dev::RunnerRole::Address.parse("ai-flow:reviewer@1.3.0")
    read.repo == "d3mlabs/ai-flow"
    read.version == "1.3.0"
    read.declaration.labels == ["ai-ask", "ai-edit"]
  end

  test "a project the lock pins no gh release of is refused naming what it does pin and the row to add" do
    Given
    lock(gh_pin(name: "other", repo: "d3mlabs/other"))

    When
    roles.read(REVIEWER)

    Then
    e = raises(Dev::Fleet::RoleSource::UnpinnedProjectError)
    e.message == "the lock pins no gh release named ai-flow (it pins: other) — a pool's role is read from the project's roles " \
      "archive, pinned in dependencies.rb (`gh \"<owner>/ai-flow\", \"^1\", assets: \"ai-flow-roles-*.zip\"`)"
  end

  test "an empty lock says so" do
    When
    roles.read(REVIEWER)

    Then
    e = raises(Dev::Fleet::RoleSource::UnpinnedProjectError)
    e.message.include?("(it pins: none)")
  end

  test "a pin whose archive is not in the store is refused naming `dev deps install`" do
    Given
    lock(gh_pin)

    When
    roles.read(REVIEWER)

    Then
    e = raises(Dev::Fleet::RoleSource::NotInstalledError)
    e.message == "ai-flow's roles archive (d3mlabs/ai-flow at v1.3.0) is pinned but not installed — run `dev deps install`"
  end

  test "what the archive refuses surfaces as a role the fleet cannot read" do
    Given "the archive installed without the role"
    lock(gh_pin)
    publish(gh_pin, "orchestrator.yml" => "labels: [x]\n")

    When
    roles.read(REVIEWER)

    Then
    e = raises(Dev::Cli::RoleArchiveLoader::NotPublishedError)
    e.is_a?(Dev::Fleet::RoleSource::RoleError)
    e.message.include?("publishes no runner role 'reviewer'")
  end

  test "a project is pinned as the lock pins it: the pin's repo, and its tag read as a version" do
    Given
    lock(gh_pin(name: "other", repo: "d3mlabs/other", version: "v2.0.1"), gh_pin)

    Expect
    roles.pinned("ai-flow") == Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.3.0")
    roles.pinned("other") == Dev::Fleet::PinnedProject.new(name: "other", repo: "d3mlabs/other", version: "2.0.1")
  end

  test "a project the lock pins no gh release of is not pinned, naming what it does pin" do
    Given
    lock(gh_pin(name: "other", repo: "d3mlabs/other"))

    When
    roles.pinned("ai-flow")

    Then
    e = raises(Dev::Fleet::RoleSource::UnpinnedProjectError)
    e.message == "the lock pins no gh release named ai-flow (it pins: other)"
  end

  test "the source Ports holds until wired reads nothing, and says what is missing" do
    When
    Dev::Fleet::NoLockRoles.new.read(REVIEWER)

    Then
    e = raises(Dev::Fleet::NoLockRoles::NotWiredError)
    e.message == "`role: ai-flow:reviewer` needs the lock's roles, and this Ports was built without one — the composition root wires " \
      "Fleet::LockedRoles as `roles:`"
  end

  test "the source Ports holds until wired pins nothing either" do
    When
    Dev::Fleet::NoLockRoles.new.pinned("ai-flow")

    Then
    e = raises(Dev::Fleet::NoLockRoles::NotWiredError)
    e.message == "a group's `workflows:` entry naming ai-flow needs the lock's pins, and this Ports was built without one — the " \
      "composition root wires Fleet::LockedRoles as `roles:`"
  end
end

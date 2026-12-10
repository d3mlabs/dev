# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/integration"
require "dev/deps/lockfile"
require "dev/deps/repository"

transform!(RSpock::AST::Transformation)
class Dev::Deps::IntegrationTest < Minitest::Test
  test "base class install_all raises NotImplementedError" do
    Given "an Integration with injected dependencies"
    repo = Dev::Deps::Repository.new
    integration = Dev::Deps::Integration.new(ui: RecordingUi.new, repository: repo, store: nil)

    When "calling install_all"
    integration.install_all([])

    Then
    raises NotImplementedError
  end

  test "base class installs its pins and has no say in the lock: lock returns the lock as given" do
    Given "the base Integration and a lock"
    integration = Dev::Deps::Integration.new(ui: RecordingUi.new, repository: Dev::Deps::Repository.new, store: nil)
    lockfile = Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "x", integration: :none, group: :app, version: "1", hash: nil, metadata: {}),
    ])

    Expect
    Dev::Deps::Integration.installs?
    integration.lock(lockfile).equal?(lockfile)
  end

  test "base class tree_key raises NotImplementedError: an integration without a tree places nothing" do
    Given "a locked dep and the base Integration"
    dep = Dev::Deps::Dependency.new(
      name: "x", integration: :none, group: :app, version: "1", hash: nil, metadata: {},
    )

    When "asking the base class where its tree is"
    error = assert_raises(NotImplementedError) { Dev::Deps::Integration.tree_key(dep) }

    Then "it says the integration installs no tree"
    error.message.include?("installs no tree")
  end

  test "tooling_group is nil by default: an integration needs no tooling of its own unless it names the group of dev's lock that holds it" do
    Given
    bare = Class.new(Dev::Deps::Integration)
    tooled = Class.new(Dev::Deps::Integration) { define_singleton_method(:tooling_group) { :acme } }

    Expect
    bare.tooling_group.nil?
    tooled.tooling_group == :acme
  end

  test "an integration is not the host prerequisite unless it says so" do
    Expect "the base default"
    Dev::Deps::Integration.host_prerequisite? == false
  end
end

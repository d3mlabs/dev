# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/update_deps_command"
require "dev/cli/dependency_service"
require "dev/deps"
require "dev/deps/dependency"
require "dev/deps/lockfile"
require "dev/deps/lockfile_service"
require "dev/deps/selection_rule"
require "support/recording_ui"
require "pathname"
require "stringio"

# The command over the dependency service: which verb the names pick, what
# it says about the outcome, and the bottle preflight over the lock written.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::UpdateDepsCommandTest < Minitest::Test
  include SorbetHelper

  def setup
    @service = typed_mock(Dev::Cli::DependencyService)
    @command = Dev::Cli::Builtins::UpdateDepsCommand.new(dependency_service: @service)
    @old_stdout = $stdout
    $stdout = StringIO.new
  end

  def teardown
    $stdout = @old_stdout
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: RecordingUi.new, project: Dev::Cli::ProjectContext.new(name: "TestProject", root: Pathname("/tmp/p")))
  end

  def pin(name, version, integration: :brew, group: :build, environments: nil, metadata: {}, rule: nil)
    placement = Dev::Deps::Placement.new(group:, environments:)
    Dev::Deps::Dependency.new(name:, integration:, placement:, version:, hash: nil, metadata:, rule:)
  end

  def outcome(lockfile, previous)
    Dev::Deps::LockfileService::Outcome.new(lockfile: Dev::Deps::Lockfile.new(lockfile), previous: Dev::Deps::Lockfile.new(previous))
  end

  test "traits: staleness-exempt (it IS the remediation), never stamps" do
    Expect "the declarative traits"
    @command.staleness_exempt? == true
    @command.stamps? == false
    !@command.hidden?
    @command.desc.include?("lockfiles")
  end

  test "call bare locks every declaration; call <name>… locks the named ones" do
    Given "a lock that does not change"
    current = outcome([pin("cmake", "4.4.4")], [pin("cmake", "4.4.4")])

    When "running dev deps update, then dev deps update cmake jq"
    @command.call(args: no_args, context:)
    @command.call(args: parsed_args(@command, ["cmake", "jq"]), context:)

    Then "each verb reached the service once, and the lock was said to be current both times"
    1 * @service.lock_all >> current
    1 * @service.lock(["cmake", "jq"]) >> current
    $stdout.string == "dev: deps.lock is current.\ndev: cmake 4.4.4 unchanged\ndev: deps.lock is current.\n"
  end

  test "call says what moved — added, moved, dropped — with the rule that chose a version, then that the lockfiles changed" do
    Given "an outcome that adds, moves and drops a pin"
    head = typed_mock(Dev::Deps::SelectionRule)
    head.stubs(:explanation).returns("series head v1 → 1.3.0; 1.4.0 cut, not deployed")
    greatest = typed_mock(Dev::Deps::SelectionRule)
    greatest.stubs(:explanation).returns(nil)
    moved = outcome(
      [pin("ai-flow", "1.3.0", integration: :gh, rule: head), pin("ninja", "1.12", rule: greatest)],
      [pin("ai-flow", "1.4.0", integration: :gh), pin("gone", "0.1")],
    )

    When "running dev deps update"
    @command.call(args: no_args, context:)

    Then
    1 * @service.lock_all >> moved
    $stdout.string == <<~OUT
      dev: moved ai-flow 1.4.0 → 1.3.0 (series head v1 → 1.3.0; 1.4.0 cut, not deployed)
      dev: added ninja 1.12
      dev: dropped gone 0.1
      dev: lockfiles updated — now run dev up to install.
    OUT
  end

  test "call <name> whose pin is already what its rule chooses says so — silence would read as ignored — and says the lock is current" do
    Given "a named pin that re-resolved to the lock's version, beside an unnamed one"
    head = typed_mock(Dev::Deps::SelectionRule)
    head.stubs(:explanation).returns("series head v1 → 1.3.0; 1.4.0 cut, not deployed")
    same = outcome(
      [pin("ai-flow", "1.3.0", integration: :gh, rule: head), pin("cmake", "4.4.4")],
      [pin("ai-flow", "1.3.0", integration: :gh), pin("cmake", "4.4.4")],
    )

    When "running dev deps update ai-flow"
    @command.call(args: parsed_args(@command, ["ai-flow"]), context:)

    Then "the named pin is said unchanged with the rule that confirmed it; the unnamed one is not mentioned"
    1 * @service.lock(["ai-flow"]) >> same
    $stdout.string == "dev: ai-flow 1.3.0 unchanged (series head v1 → 1.3.0; 1.4.0 cut, not deployed)\ndev: deps.lock is current.\n"
  end

  test "call says the lockfiles changed when the lock did without a move: a pin gaining its source" do
    Given "an outcome whose only change is a source"
    changed = outcome([pin("cmake", "4.4.4").with(source: "homebrew/core@0f1")], [pin("cmake", "4.4.4")])

    When "running dev deps update"
    @command.call(args: no_args, context:)

    Then
    1 * @service.lock_all >> changed
    $stdout.string == "dev: lockfiles updated — now run dev up to install.\n"
  end

  test "call has nothing to lock for a project without dependencies.rb, and says so" do
    Given "a service with no manifest to read"
    @service.stubs(:lock_all).raises(Dev::Deps::ManifestNotFoundError, "no manifest at /tmp/p/dependencies.rb")

    When "running dev deps update"
    @command.call(args: no_args, context:)

    Then
    $stdout.string == "dev: no dependencies.rb — nothing to lock.\n"
  end

  test "call lets a name the manifest does not declare refuse the run, in the service's words" do
    Given
    @service.stubs(:lock).with(["ghost"]).raises(Dev::Cli::DependencyService::UnknownDeclarationError, "dependencies.rb declares no ghost — its declarations are: cmake")

    When "running dev deps update ghost"
    @command.call(args: parsed_args(@command, ["ghost"]), context:)

    Then
    error = raises Dev::Cli::DependencyService::UnknownDeclarationError
    error.message == "dependencies.rb declares no ghost — its declarations are: cmake"
  end

  test "call warns for each build-group formula the image build would compile from source" do
    Given "a lock with a bottled build formula, a source-only build formula, a source-only app formula, " \
      "and a source-only build formula Mac hosts alone hold"
    locked = outcome(
      [
        pin("cmake", "4.4.3", metadata: { "format" => "bottle" }),
        pin("wwise-cli", "1.0.0", metadata: { "tap" => "d3mlabs/d3mlabs", "format" => "source" }),
        pin("jq", "1.7", group: :app, metadata: { "format" => "source" }),
        pin("xcodes", "1.6.2", environments: [Dev::Deps::Environment::Host.new(os: :darwin)], metadata: { "tap" => "xcodesorg/made", "format" => "source" }),
      ],
      [],
    )

    When "running dev deps update"
    @command.call(args: no_args, context:)

    Then "only the source formula the image build installs is named — format matters there, and the Mac-only one never reaches the image"
    1 * @service.lock_all >> locked
    $stdout.string.include?("dev: wwise-cli has no x86_64_linux bottle — the image build compiles it from source.\n")
    !$stdout.string.include?("cmake has no")
    !$stdout.string.include?("jq has no")
    !$stdout.string.include?("xcodes has no")
    $stdout.string.end_with?("dev: lockfiles updated — now run dev up to install.\n")
  end

  test "call refuses --all as a flag it does not know: the bare verb is the full re-lock" do
    When "parsing dev deps update --all"
    parsed_args(@command, ["--all"])

    Then
    error = raises Dev::Cli::FlagVocabulary::UnknownFlagError
    error.message.include?("unknown flag '--all'")
    @command.flags.empty?
  end
end

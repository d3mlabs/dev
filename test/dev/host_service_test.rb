# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/host_service"
require "dev/settings"
require "dev/shell_rc_hook"
require "etc"
require "fileutils"
require "json"
require "pathname"
require "rbconfig"
require "stringio"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::HostServiceTest < Minitest::Test
  include SorbetHelper

  # Records every brew invocation instead of running it — the executor is
  # the true boundary; everything else (settings layers, Brewfile) uses
  # real files in temp dirs.
  class RecordingExecutor
    attr_reader :commands

    # @param fail_subcommands [Array<String>] brew subcommands whose run
    #   reports failure (e.g. ["upgrade"]), for the warn-only branches
    # @param info [Hash{String => Hash}] what `brew info --json=v2` reports per
    #   formula (full name → {"linked_keg", "stable", "tap", "dependencies"});
    #   a formula absent from it is reported as brew reports an unknown one
    def initialize(run_result: true, quiet_result: false, fail_subcommands: [], info: {})
      @commands = []
      @run_result = run_result
      @quiet_result = quiet_result
      @fail_subcommands = fail_subcommands
      @info = info
    end

    def run(*cmd)
      @commands << cmd
      return false if @fail_subcommands.include?(cmd[1])

      @run_result
    end

    def quiet?(*cmd)
      @commands << cmd
      @quiet_result
    end

    def capture(*cmd)
      @commands << cmd
      return nil unless cmd[0..2] == ["brew", "info", "--json=v2"]

      names = cmd[3..]
      return nil unless names.all? { |name| @info.key?(name) }

      formulae = names.map do |name|
        facts = @info.fetch(name)
        { "full_name" => name, "tap" => facts.fetch("tap", "d3mlabs/d3mlabs"), "dependencies" => facts.fetch("dependencies", []),
          "linked_keg" => facts["linked_keg"], "versions" => { "stable" => facts.fetch("stable") } }
      end
      JSON.generate({ "formulae" => formulae })
    end
  end

  test "converge_tooling is a no-op on a brewless machine (no system config location)" do
    Given "settings that resolve no brew prefix"
    dir = Dir.mktmpdir("dev-host-service-test-")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)
    settings = service.instance_variable_get(:@settings)

    When "converging the tooling"
    outcome = service.converge_tooling

    Then "brew is never invoked; an empty layer is converged, nothing was left undone"
    _ * settings.system_config_path >> nil
    executor.commands.empty?
    outcome == Dev::HostService::TOOLING_CONVERGED

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#337: on a Linux build host the brew prefix belongs to the runner
  # user; the operator's own `dev up` there must not warn about a brew it
  # was never meant to write. dev#622: what it did is returned, so the one
  # summary that reports the host layer (the projectless `dev up`) can
  # say the layer was skipped and whose it is.
  test "a brew prefix the caller cannot write is skipped silently — no self-update, no Brewfile, nothing on stderr — and the outcome names the owner" do
    Given "a deployment and a Brewfile, on a host whose prefix is runner's"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    File.write(File.join(dir, "etc", "Brewfile"), "brew \"zstd\"\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor, prefix_writable: -> { false }, prefix_owner: -> { "runner" })

    When "converging the tooling"
    outcome = nil
    stderr = capture_stderr { outcome = service.converge_tooling }

    Then "brew is never invoked and nothing is said; the outcome is the skip, with the owner"
    executor.commands.empty?
    stderr.empty?
    outcome.skipped
    outcome.prefix_owner == "runner"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a skipped layer whose prefix owner cannot be read is still a skip, owner unknown" do
    Given "an unwritable prefix nobody's name comes back for"
    dir = Dir.mktmpdir("dev-host-service-test-")
    service = build_service(dir, prefix_writable: -> { false }, prefix_owner: -> {})

    When "converging the tooling"
    outcome = service.converge_tooling

    Then
    outcome.skipped
    outcome.prefix_owner.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a writable prefix converges the layer and says so" do
    Given "a named deployment on a prefix the caller owns"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    outcome = service.converge_tooling

    Then "brew ran and the outcome is converged"
    !executor.commands.empty?
    outcome == Dev::HostService::TOOLING_CONVERGED
    !outcome.skipped

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the default owner probe names who owns the machine's brew prefix" do
    Given "a prefix this process made"
    dir = Dir.mktmpdir("dev-host-service-test-")

    When
    owned_by = Dev::HostService.default_prefix_owner.call

    Then "settings know the prefix; its owner is this process's user"
    1 * Dev::Settings.brew_prefix >> dir
    owned_by == Etc.getpwuid(Process.uid).name

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the default owner probe answers nil without a brew prefix" do
    When
    owned_by = Dev::HostService.default_prefix_owner.call

    Then
    1 * Dev::Settings.brew_prefix >> nil
    owned_by.nil?
  end

  test "the writability probe answers for the Cellar when there is one, the prefix itself when not, and false for no prefix" do
    Given "a prefix with a Cellar the caller owns, one whose Cellar is read-only, and one with no Cellar yet"
    dir = Dir.mktmpdir("dev-host-service-test-")
    owned = File.join(dir, "owned")
    foreign = File.join(dir, "foreign")
    bare = File.join(dir, "bare")
    FileUtils.mkdir_p([File.join(owned, "Cellar"), File.join(foreign, "Cellar"), bare])
    File.chmod(0o555, File.join(foreign, "Cellar"))

    Expect "the Cellar decides when present; root sees everything as writable, so the read-only case is skipped for it"
    Dev::HostService.prefix_writable?(owned)
    Process.uid.zero? || !Dev::HostService.prefix_writable?(foreign)
    Dev::HostService.prefix_writable?(bare)
    !Dev::HostService.prefix_writable?(nil)
    !Dev::HostService.prefix_writable?(File.join(dir, "missing"))

    Cleanup
    File.chmod(0o755, File.join(foreign, "Cellar"))
    FileUtils.rm_rf(dir)
  end

  test "the default probe asks for the machine's brew prefix" do
    When
    writable = Dev::HostService.default_prefix_writable.call

    Then "settings know the prefix; one that is not there is not writable"
    1 * Dev::Settings.brew_prefix >> "/nonexistent/prefix"
    !writable
  end

  test "a bare host runs the self-update but has nothing to upgrade or bundle" do
    Given "no deployment config, no Brewfile, dev-core not brew-installed"
    dir = Dir.mktmpdir("dev-host-service-test-")
    executor = RecordingExecutor.new(quiet_result: false)
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    service.converge_tooling

    Then "brew update + the dev-core check ran, nothing upgraded or bundled"
    executor.commands == [
      ["brew", "update", "--quiet"],
      ["brew", "list", "--formula", "--versions", "dev-core"],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a named deployment upgrades exactly that formula" do
    Given "a system config naming the deployment"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the scoped upgrade targets the self-named formula, with no warning"
    executor.commands.include?(["brew", "upgrade", "--quiet", "d3mlabs/d3mlabs/dev"])
    stderr.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The deployment formula, its same-tap dependency, and the box after a
  # `dev deploy brew --release 0.9.16` from 0.9.17: the tap is behind the
  # linked kegs.
  ROLLED_BACK_TAP = {
    "d3mlabs/d3mlabs/dev" => { "linked_keg" => "0.9.17", "stable" => "0.9.16", "dependencies" => ["d3mlabs/d3mlabs/dev-core", "gh", "ruby"] },
    "d3mlabs/d3mlabs/dev-core" => { "linked_keg" => "0.9.17", "stable" => "0.9.16" },
  }.freeze

  test "a deployment whose linked keg is past the tap's formula is reinstalled with its same-tap dependencies, dependencies first" do
    Given "the tap rolled back to 0.9.16 under a host on 0.9.17"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new(info: ROLLED_BACK_TAP)
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "both formulas are reinstalled at the tap's version, the dependency first; no upgrade runs; no warning"
    executor.commands.include?(["brew", "reinstall", "--quiet", "d3mlabs/d3mlabs/dev-core", "d3mlabs/d3mlabs/dev"])
    executor.commands.none? { |cmd| cmd[0..1] == ["brew", "upgrade"] }
    stderr.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a host #{state} the tap's formula upgrades as before: #{linked} under stable 0.9.16" do
    Given "the deployment's linked keg and the tap's version"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new(info: {
      "d3mlabs/d3mlabs/dev" => { "linked_keg" => linked, "stable" => "0.9.16", "dependencies" => ["d3mlabs/d3mlabs/dev-core"] },
      "d3mlabs/d3mlabs/dev-core" => { "linked_keg" => linked, "stable" => "0.9.16" },
    })
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    service.converge_tooling

    Then "the scoped upgrade runs and nothing is reinstalled"
    executor.commands.include?(["brew", "upgrade", "--quiet", "d3mlabs/d3mlabs/dev"])
    executor.commands.none? { |cmd| cmd[0..1] == ["brew", "reinstall"] }

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    state        | linked
    "level with" | "0.9.16"
    "behind"     | "0.9.15"
    "without"    | nil
  end

  test "only the formulas past the tap are reinstalled: a dependency already at the tap's version is left alone" do
    Given "dev on 0.9.17 over a dev-core already back at 0.9.16"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new(info: {
      "d3mlabs/d3mlabs/dev" => { "linked_keg" => "0.9.17", "stable" => "0.9.16", "dependencies" => ["d3mlabs/d3mlabs/dev-core"] },
      "d3mlabs/d3mlabs/dev-core" => { "linked_keg" => "0.9.16", "stable" => "0.9.16" },
    })
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    service.converge_tooling

    Then
    executor.commands.include?(["brew", "reinstall", "--quiet", "d3mlabs/d3mlabs/dev"])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed reinstall warns with the formulas named and still converges the Brewfile" do
    Given "the rolled-back tap and a brew whose reinstall fails"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    brewfile = write_brewfile(dir, %(cask "cursor-cli"\n))
    executor = RecordingExecutor.new(info: ROLLED_BACK_TAP, fail_subcommands: ["reinstall"])
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then
    stderr.include?("brew reinstall d3mlabs/d3mlabs/dev-core d3mlabs/d3mlabs/dev failed")
    executor.commands.last == ["brew", "bundle", "install", "--file=#{brewfile}"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "when brew cannot report the formula the upgrade runs as before" do
    Given "a deployment brew info does not know"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    service.converge_tooling

    Then
    executor.commands.include?(["brew", "upgrade", "--quiet", "d3mlabs/d3mlabs/dev"])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a malformed deployment_formula never reaches brew" do
    Given "a hostile value that would parse as a brew flag"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, 'deployment_formula: "--force evil"' + "\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "no upgrade is attempted and the rejection is warned"
    executor.commands.none? { |cmd| cmd[0..1] == ["brew", "upgrade"] }
    stderr.include?("malformed deployment_formula")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "'#{formula}' (#{shape}) keeps its spelling through to brew upgrade" do
    Given "a deployment named with that token shape"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: #{formula}\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the scoped upgrade targets the formula as spelled, with no warning"
    executor.commands.include?(["brew", "upgrade", "--quiet", formula])
    stderr.empty?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    formula             | shape
    "d3mlabs/tap/dev@2" | "tap-qualified versioned"
    "org/tap/libc++"    | "tap-qualified plused"
  end

  test "'#{formula}' (#{reason}) is rejected as malformed" do
    Given "a deployment_formula that is not a canonical brew token"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: #{formula}\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "no upgrade is attempted and the rejection is warned"
    executor.commands.none? { |cmd| cmd[0..1] == ["brew", "upgrade"] }
    stderr.include?("malformed deployment_formula")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    formula    | reason
    "foo/bar"  | "two segments is not a formula reference"
    "Dev-Core" | "brew's canonical tap form is lowercase"
  end

  test "an unset key falls back to dev-core when it is brew-installed" do
    Given "no deployment config, dev-core installed"
    dir = Dir.mktmpdir("dev-host-service-test-")
    executor = RecordingExecutor.new(quiet_result: true)
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    service.converge_tooling

    Then "the tapless individual's tool self-updates"
    executor.commands.include?(["brew", "upgrade", "--quiet", "dev-core"])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a Brewfile beside the system config converges via brew bundle" do
    Given "an org Brewfile in etc"
    dir = Dir.mktmpdir("dev-host-service-test-")
    brewfile = write_brewfile(dir, %(cask "cursor-cli"\n))
    executor = RecordingExecutor.new(quiet_result: false)
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    service.converge_tooling

    Then "brew bundle runs against the etc Brewfile as the last step"
    executor.commands.last == ["brew", "bundle", "install", "--file=#{brewfile}"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1000: brew protects etc/, so an upgraded deployment's payload lands
  # beside the file it would have replaced, as `<name>.default`, and the
  # host kept converging a Brewfile dev had stopped shipping.
  test "a .default brew left beside the deployment's #{name} is adopted in its place" do
    Given "a stale #{name} and the fresh copy brew left beside it"
    dir = Dir.mktmpdir("dev-host-service-test-")
    stale = write_payload(dir, name, stale_content)
    write_payload(dir, "#{name}.default", fresh_content)
    service = build_service(dir, brew_executor: RecordingExecutor.new)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the fresh copy is the file, nothing is left beside it, and the adoption is said"
    File.read(stale) == fresh_content
    !File.exist?("#{stale}.default")
    stderr.include?("dev: #{name}: adopted the deployment's copy")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    name         | stale_content                        | fresh_content
    "Brewfile"   | %(cask "cursor-cli"\n)               | "# Empty for now\n"
    "config.yml" | "deployment_formula: old/tap/dev\n" | "deployment_formula: d3mlabs/d3mlabs/dev\n"
  end

  test "the Brewfile converges after its adoption, so brew bundle reads the deployment's current list" do
    Given "a stale Brewfile, the fresh copy beside it, and the brew trail recorded"
    dir = Dir.mktmpdir("dev-host-service-test-")
    brewfile = write_brewfile(dir, %(cask "cursor-cli"\n))
    write_payload(dir, "Brewfile.default", "# Empty for now\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    capture_stderr { service.converge_tooling }

    Then "brew bundle ran last, against the adopted file"
    executor.commands.last == ["brew", "bundle", "install", "--file=#{brewfile}"]
    File.read(brewfile) == "# Empty for now\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a .default identical to the payload file is removed without a word" do
    Given "a Brewfile and a byte-identical .default beside it"
    dir = Dir.mktmpdir("dev-host-service-test-")
    brewfile = write_brewfile(dir, "# Empty for now\n")
    write_payload(dir, "Brewfile.default", "# Empty for now\n")
    service = build_service(dir, brew_executor: RecordingExecutor.new)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the .default is gone, the file is as it was, and nothing was said"
    !File.exist?("#{brewfile}.default")
    File.read(brewfile) == "# Empty for now\n"
    !stderr.include?("adopted")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1219: five `dev up`s at once (one per node worktree) each saw the
  # kept copy and raced for the one move; the losers raised out of `dev
  # up`. Hygiene is warn-only: a move that cannot happen is a warning, and
  # the Brewfile still converges.
  test "a kept copy that cannot be moved is a warning, not a failure, and the Brewfile still converges" do
    Given "a stale Brewfile, the fresh copy beside it, in a payload directory the caller cannot write"
    dir = Dir.mktmpdir("dev-host-service-test-")
    brewfile = write_brewfile(dir, %(cask "cursor-cli"\n))
    kept = write_payload(dir, "Brewfile.default", "# Empty for now\n")
    File.chmod(0o555, File.dirname(brewfile))
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the adoption is a warning naming both paths, nothing moved, and brew bundle ran last"
    stderr.include?("dev: warning: could not adopt #{kept} as #{brewfile}")
    File.exist?(kept)
    File.read(brewfile) == %(cask "cursor-cli"\n)
    executor.commands.last == ["brew", "bundle", "install", "--file=#{brewfile}"]

    Cleanup
    File.chmod(0o755, File.dirname(brewfile))
    FileUtils.rm_rf(dir)
  end

  test "a kept copy another `dev up` adopted first is nothing to adopt and nothing to say" do
    Given "a Brewfile and no .default beside it — the kept copy already moved by a concurrent converge"
    dir = Dir.mktmpdir("dev-host-service-test-")
    brewfile = write_brewfile(dir, "# Empty for now\n")
    service = build_service(dir, brew_executor: RecordingExecutor.new)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the file is as it was and nothing about adoption was said"
    File.read(brewfile) == "# Empty for now\n"
    !stderr.include?("adopt")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed scoped upgrade warns and still converges the Brewfile" do
    Given "a named deployment whose upgrade fails"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    brewfile = write_brewfile(dir, %(cask "cursor-cli"\n))
    executor = RecordingExecutor.new(fail_subcommands: ["upgrade"])
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the failure is a warning and the Brewfile step still ran"
    stderr.include?("brew upgrade d3mlabs/d3mlabs/dev failed")
    executor.commands.last == ["brew", "bundle", "install", "--file=#{brewfile}"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed brew bundle warns instead of blocking" do
    Given "an org Brewfile whose converge fails"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_brewfile(dir, %(cask "cursor-cli"\n))
    executor = RecordingExecutor.new(quiet_result: false, fail_subcommands: ["bundle"])
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the failure surfaces as a warning naming the Brewfile"
    stderr.include?("brew bundle failed")
    stderr.include?("Brewfile")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed brew update warns and skips the upgrade, but the Brewfile still converges" do
    Given "an offline machine (every streamed brew command fails)"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    executor = RecordingExecutor.new(run_result: false)
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "no upgrade was attempted and the failure is a warning"
    executor.commands.none? { |cmd| cmd[0..1] == ["brew", "upgrade"] }
    stderr.include?("brew update failed")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the real brew executor's run maps exit status to a boolean" do
    Given "the production executor, the provisioning guard lifted — run is an install seam"
    previous = allow_provisioning
    executor = Dev::HostService::BrewExecutor.new

    Expect "success and failure map to booleans, and a missing binary is false"
    executor.run(RbConfig.ruby, "-e", "exit 0") == true
    executor.run(RbConfig.ruby, "-e", "exit 1") == false
    executor.run("definitely-not-a-command-#{Process.pid}") == false

    Cleanup
    restore_provisioning_guard(previous)
  end

  test "the real brew executor's run is a provisioning seam: armed, the guard refuses it naming the command (dev#827)" do
    Given "the production executor under the armed guard (test_helper arms it for every test)"
    executor = Dev::HostService::BrewExecutor.new

    When "a brew mutation is asked for"
    executor.run("brew", "bundle", "install", "--file=/etc/dev/Brewfile")

    Then "the kill-switch fires before anything runs, naming the command and the seam to inject"
    e = raises Dev::ProvisioningGuard::ForbiddenError
    e.message.include?("refusing to run brew bundle install --file=/etc/dev/Brewfile")
    e.message.include?("HostService.new(brew_executor: …)")
  end

  test "the real brew executor's quiet? answers success without streaming output" do
    Given "the production executor"
    executor = Dev::HostService::BrewExecutor.new

    Expect "exit status maps to a boolean and a missing binary is false, not an exception"
    executor.quiet?(RbConfig.ruby, "-e", "puts :ok") == true
    executor.quiet?(RbConfig.ruby, "-e", "exit 1") == false
    executor.quiet?("definitely-not-a-command-#{Process.pid}") == false
  end

  test "an etc config.yml without a resolvable deployment_formula warns with the remedy" do
    Given "a deployment config that forgot to name itself"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "plans_repo: acme/plans\n")
    service = build_service(dir, brew_executor: RecordingExecutor.new)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "the warning names the failure and the one-command fix"
    stderr.include?("no deployment_formula is set")
    stderr.include?("dev config set deployment_formula")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the unnamed-deployment warning is silenced by a higher layer naming it" do
    Given "a keyless system config but a user file naming the deployment"
    dir = Dir.mktmpdir("dev-host-service-test-")
    write_system_config(dir, "plans_repo: acme/plans\n")
    write_user_config(dir, "deployment_formula: acme/tap/dev\n")
    executor = RecordingExecutor.new
    service = build_service(dir, brew_executor: executor)

    When "converging the tooling"
    stderr = capture_stderr { service.converge_tooling }

    Then "no warning, and the user-layer target is upgraded"
    stderr.empty?
    executor.commands.include?(["brew", "upgrade", "--quiet", "acme/tap/dev"])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_rc_hook delegates to the shell RC hook installer" do
    Given "a service over a mocked hook installer"
    dir = Dir.mktmpdir("dev-host-service-test-")
    hook_installer = typed_mock(Dev::Cd::HookInstaller)
    service = build_service(dir, hook_installer: hook_installer)

    When "ensuring the RC hook"
    service.install_rc_hook

    Then "the installer received ensure_installed"
    1 * hook_installer.ensure_installed

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_rc_hook warns about an unsupported shell instead of raising: dev up must not block on a convenience" do
    Given "a service whose hook installer is over a plain sh user"
    dir = Dir.mktmpdir("dev-host-service-test-")
    rc_hook = Dev::ShellRcHook.new(shell: "/bin/sh", home: File.join(dir, "home"), interactive: true)
    service = build_service(dir, hook_installer: Dev::Cd::HookInstaller.new(rc_hook: rc_hook))

    When "ensuring the RC hook"
    stderr = capture_stderr { service.install_rc_hook }

    Then "the refusal is a warning naming the supported set"
    stderr.include?("warning: the dev cd shell hook was not installed")
    stderr.include?("zsh, bash, fish")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "sync_skills outside any project materializes only dev's own channel" do
    Given "a service over a mocked materializer"
    dir = Dir.mktmpdir("dev-host-service-test-")
    materializer = typed_mock(Dev::Skills::Materializer)
    own = Dev::Skills::OwnSkills.new(root: File.join(dir, "global"))
    service = build_service(dir, materializer: materializer, own_skills: own)

    When "syncing skills with no project context"
    service.sync_skills

    Then "the materializer received the own channel alone"
    1 * materializer.sync([own])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "sync_skills inside a project adds the project's gem channel" do
    Given "a service over a mocked materializer and a recording package channel factory"
    dir = Dir.mktmpdir("dev-host-service-test-")
    materializer = typed_mock(Dev::Skills::Materializer)
    own = Dev::Skills::OwnSkills.new(root: File.join(dir, "global"))
    gem = Dev::Skills::CorpusChannel.new(name: "gem", root: File.join(dir, "project"), corpus_root: File.join(dir, "gems"))
    gh = Dev::Skills::CorpusChannel.new(name: "gh", root: File.join(dir, "project"), corpus_root: File.join(dir, "trees"))
    roots = []
    factory = lambda do |project_root|
      roots << project_root
      [gem, gh]
    end
    service = build_service(dir, materializer: materializer, own_skills: own, package_skills_factory: factory)

    When "syncing skills inside a project"
    service.sync_skills(project_root: "/tmp/some-project")

    Then "the package channels were built for that project and materialized after the own channel, in their order"
    1 * materializer.sync([own, gem, gh])
    roots == [Pathname("/tmp/some-project")]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "sync_skills inside a project sweeps the legacy flat gem links before materializing" do
    Given "a project carrying a pre-#250 gem link and a user link in its skills dir"
    dir = Dir.mktmpdir("dev-host-service-test-")
    project = Pathname(dir) / "repo"
    skills = project / ".agents" / "skills"
    FileUtils.mkdir_p(skills)
    File.symlink("/nowhere/rspock", skills / "gem-rspock--rspock")
    File.symlink("/nowhere/mine", skills / "mine")
    materializer = typed_mock(Dev::Skills::Materializer)
    own = Dev::Skills::OwnSkills.new(root: File.join(dir, "global"))
    gem = Dev::Skills::CorpusChannel.new(name: "gem", root: skills / "dev", corpus_root: File.join(dir, "gems"))
    service = build_service(dir, materializer: materializer, own_skills: own, package_skills_factory: ->(_root) { [gem] })

    When "syncing skills inside the project"
    service.sync_skills(project_root: project)

    Then "the legacy link is gone, the user's stands"
    _ * materializer.sync
    !File.symlink?(skills / "gem-rspock--rspock")
    File.symlink?(skills / "mine")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "skill_channels lists own, org (when configured), and the package channels (when in a project), in that order" do
    Given "a service with a configured synchronizer and a package channel factory"
    dir = Dir.mktmpdir("dev-host-service-test-")
    own = Dev::Skills::OwnSkills.new(root: File.join(dir, "global"))
    gem = Dev::Skills::CorpusChannel.new(name: "gem", root: File.join(dir, "project"), corpus_root: File.join(dir, "gems"))
    org = Dev::Skills::CorpusChannel.new(name: "org", root: File.join(dir, "global"), corpus_root: File.join(dir, "cache"))
    synchronizer = typed_mock(Dev::Learnings::Synchronizer)
    service = build_service(dir, own_skills: own, package_skills_factory: ->(_root) { [gem] }, synchronizer: synchronizer)

    When "listing the channels inside and outside a project"
    in_project = service.skill_channels(project_root: "/tmp/some-project")
    outside = service.skill_channels

    Then "all three in a project, own + org outside one"
    _ * synchronizer.org_channel >> org
    in_project == [own, org, gem]
    outside == [own, org]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1026: the package channels come from the lock — the gem set, then one
  # channel per tree integration the lock pins — not from a hand list.
  test "the default package channels are the gem set and one channel per tree integration in the project's lock" do
    Given "a project whose lock pins a gh upstream and a brew tool, and a store"
    dir = Dir.mktmpdir("dev-host-service-test-")
    project = Pathname(dir) / "repo"
    project.mkpath
    (project / "deps.lock").write(<<~LOCK)
      brew:
        jq:
          group: dev
          version: "1.7"
      gh:
        ai-flow:
          group: dev
          version: v1.2.5
          repo: d3mlabs/ai-flow
    LOCK
    store = Dev::Deps::LocalStore.new(data_root: File.join(dir, "data"), job: nil)

    When "building the default package channels"
    channels = Dev::HostService.default_package_skills(project, store: store)

    Then "gem first, then gh; nothing for brew"
    channels.map(&:name) == ["gem", "gh"]
    channels.first.is_a?(Dev::Deps::GemSkills)
    channels.all? { |channel| channel.root == project / ".agents" / "skills" / "dev" }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "skill_channels skips the org channel on an unconfigured machine" do
    Given "a service whose synchronizer is the unconfigured null object"
    dir = Dir.mktmpdir("dev-host-service-test-")
    saved_env = ENV.delete("DEV_KNOWLEDGE_REPO")
    own = Dev::Skills::OwnSkills.new(root: File.join(dir, "global"))
    service = build_service(dir, own_skills: own)

    Expect "only the own channel"
    service.skill_channels == [own]

    Cleanup
    ENV["DEV_KNOWLEDGE_REPO"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "sync_learnings hands the project root to the best-effort synchronizer" do
    Given "a service over a mocked synchronizer"
    dir = Dir.mktmpdir("dev-host-service-test-")
    synchronizer = typed_mock(Dev::Learnings::Synchronizer)
    service = build_service(dir, synchronizer: synchronizer)

    When "syncing learnings inside a project"
    service.sync_learnings(project_root: Pathname.new("/tmp/some-project"))

    Then "the synchronizer received the best-effort sync with the root"
    1 * synchronizer.sync(project_root: Pathname.new("/tmp/some-project"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "sync_learnings outside any project syncs the machine-global parts" do
    Given "a service over a mocked synchronizer"
    dir = Dir.mktmpdir("dev-host-service-test-")
    synchronizer = typed_mock(Dev::Learnings::Synchronizer)
    service = build_service(dir, synchronizer: synchronizer)

    When "syncing learnings with no project context"
    service.sync_learnings

    Then "the synchronizer received a nil project root"
    1 * synchronizer.sync(project_root: nil)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  private

  # Hermetic service: settings layers and Brewfile live under the test's
  # temp dir; the brew executor is faked, and the delegation collaborators
  # are injectable per test.
  def build_service(dir, brew_executor: RecordingExecutor.new, hook_installer: Dev::Cd::HookInstaller.new,
                    materializer: Dev::Skills::Materializer.new,
                    own_skills: Dev::Skills::OwnSkills.new(root: File.join(dir, "global")),
                    package_skills_factory: ->(root) { [Dev::Deps::GemSkills.new(project_root: root)] },
                    synchronizer: nil, prefix_writable: -> { true }, prefix_owner: -> { "human" })
    settings = Dev::Settings.new(
      config_path: File.join(dir, "user", "config.yml"),
      system_config_path: File.join(dir, "etc", "config.yml"),
    )
    Dev::HostService.new(
      settings: settings,
      brew_executor: brew_executor,
      hook_installer: hook_installer,
      materializer: materializer,
      own_skills: own_skills,
      package_skills_factory: package_skills_factory,
      synchronizer: synchronizer || Dev::Learnings::Synchronizer.for(settings: settings, materializer: materializer),
      prefix_writable: prefix_writable,
      prefix_owner: prefix_owner,
    )
  end

  def write_system_config(dir, content)
    path = File.join(dir, "etc", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def write_user_config(dir, content)
    path = File.join(dir, "user", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  # @return [String] the Brewfile path (beside the system config, as a
  #   deployment ships it)
  def write_brewfile(dir, content)
    write_payload(dir, "Brewfile", content)
  end

  # @return [String] the path of a file in the deployment's etc/dev/ — a
  #   payload file, or the .default brew leaves beside one it kept
  def write_payload(dir, name, content)
    path = File.join(dir, "etc", name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def capture_stderr
    old_stderr = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = old_stderr
  end
end

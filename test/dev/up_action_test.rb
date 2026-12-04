# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "open3"
require "tmpdir"
require "yaml"

# The `d3mlabs/dev/up` action's shell, run against a fake `brew` on PATH.
# The steps are inline bash, so the test reads them out of action.yml and
# runs them as the job would.
transform!(RSpock::AST::Transformation)
class UpActionTest < Minitest::Test
  ACTION = File.expand_path("../../up/action.yml", __dir__)

  # A `brew` that records each call to %<calls>s and refuses the first
  # %<refusals>d of each subcommand the way brew refuses a concurrent one —
  # outright, not by waiting on its lock — then succeeds. Its prefix is
  # %<prefix>s (the opt links under it say what is linked), its tap
  # carries every formula at %<stable>s, and dev's direct dependencies
  # are %<deps>s.
  FAKE_BREW = <<~'SH'
    #!/bin/sh
    case "$1" in
      --prefix) echo "%<prefix>s"; exit 0 ;;
      info) echo "==> $2: stable %<stable>s"; echo "a formula"; exit 0 ;;
      deps) printf '%%s\n' %<deps>s; exit 0 ;;
    esac
    echo "$*" >> "%<calls>s"
    count=$(grep -c "^$1" "%<calls>s")
    if [ "$count" -le %<refusals>d ]; then
      case "$1" in
        update) echo "Error: Another \`brew update\` process is already running." >&2 ;;
        upgrade) echo "Error: A \`brew upgrade\` process has already locked dev." >&2 ;;
      esac
      exit 1
    fi
    echo "ok $1"
  SH

  # The named step's `run:` script.
  def step_script(name)
    steps = YAML.safe_load(File.read(ACTION)).fetch("runs").fetch("steps")
    steps.find { |step| step["name"] == name }.fetch("run")
  end

  # FAKE_BREW installed on a bin directory under dir, with dir as its
  # prefix; returns that directory. `linked` names the version each opt
  # link points at (none when nil); `stable` the tap's version.
  def fake_brew(dir, refusals:, stable: "0.9.16", linked: "0.9.16", deps: %w[d3mlabs/d3mlabs/dev-core gh ruby])
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(dir, "calls"), "")
    File.write(File.join(bin, "brew"), format(FAKE_BREW, calls: File.join(dir, "calls"), refusals: refusals, prefix: dir, stable: stable, deps: deps.map { |d| "'#{d}'" }.join(" ")))
    File.chmod(0o755, File.join(bin, "brew"))
    if linked
      %w[dev dev-core].each do |name|
        keg = File.join(dir, "Cellar", name, linked)
        FileUtils.mkdir_p(keg)
        FileUtils.mkdir_p(File.join(dir, "opt"))
        File.symlink(keg, File.join(dir, "opt", name))
      end
    end
    bin
  end

  def calls(dir)
    File.read(File.join(dir, "calls")).lines(chomp: true)
  end

  def run_upgrade_step(bin)
    Open3.capture3({ "PATH" => "#{bin}:#{ENV.fetch("PATH")}", "BREW_WAIT_SECONDS" => "0" }, "bash", "-e", "-o", "pipefail", "-c", step_script("Upgrade dev"))
  end

  test "Upgrade dev waits its turn when another slot's brew holds the lock, then runs update and upgrade once each more" do
    Given "a brew that refuses the first update and the first upgrade as a concurrent one"
    dir = Dir.mktmpdir("dev-up-action-")
    bin = fake_brew(dir, refusals: 1)

    When
    out, err, status = Open3.capture3({ "PATH" => "#{bin}:#{ENV.fetch("PATH")}", "BREW_WAIT_SECONDS" => "0" }, "bash", "-e", "-o", "pipefail", "-c", step_script("Upgrade dev"))

    Then "the step succeeds, having retried each command exactly once"
    status.success?
    File.read(File.join(dir, "calls")).lines(chomp: true) == ["update", "update", "upgrade d3mlabs/d3mlabs/dev", "upgrade d3mlabs/d3mlabs/dev"]
    out.include?("ok update") && out.include?("ok upgrade")
    err.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Upgrade dev gives up on a lock nobody releases, with brew's words" do
    Given "a brew that refuses every call as a concurrent one"
    dir = Dir.mktmpdir("dev-up-action-")
    bin = fake_brew(dir, refusals: 1000)

    When
    _out, err, status = Open3.capture3({ "PATH" => "#{bin}:#{ENV.fetch("PATH")}", "BREW_WAIT_SECONDS" => "0" }, "bash", "-e", "-o", "pipefail", "-c", step_script("Upgrade dev"))

    Then "it stops at the retry budget, never reaching upgrade"
    !status.success?
    err.include?("Another `brew update` process is already running")
    File.read(File.join(dir, "calls")).lines.count == 24

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Upgrade dev with the linked kegs #{state} the tap's formula #{outcome}" do
    Given "a tap at 0.9.16 and dev and dev-core linked at #{linked.inspect}"
    dir = Dir.mktmpdir("dev-up-action-")
    bin = fake_brew(dir, refusals: 0, stable: "0.9.16", linked:)

    When
    out, err, status = run_upgrade_step(bin)

    Then "the host follows the formula both ways: a keg past it is reinstalled at the tap's version, dependencies first; otherwise the upgrade runs as before"
    status.success?
    calls(dir) == ["update", expected]
    err.empty?
    out.include?("linked past the tap's formula") == (expected.start_with?("reinstall"))

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    state         | linked   | outcome                                | expected
    "past"        | "0.9.17" | "reinstalls both at the tap's version" | "reinstall d3mlabs/d3mlabs/dev-core d3mlabs/d3mlabs/dev"
    "level with"  | "0.9.16" | "upgrades (a no-op)"                   | "upgrade d3mlabs/d3mlabs/dev"
    "behind"      | "0.9.15" | "upgrades"                             | "upgrade d3mlabs/d3mlabs/dev"
    "absent from" | nil      | "upgrades"                             | "upgrade d3mlabs/d3mlabs/dev"
  end

  test "Upgrade dev reinstalls only the formulas past the tap" do
    Given "dev linked at 0.9.17 over a dev-core already back at 0.9.16"
    dir = Dir.mktmpdir("dev-up-action-")
    bin = fake_brew(dir, refusals: 0, stable: "0.9.16", linked: "0.9.17")
    FileUtils.rm(File.join(dir, "opt", "dev-core"))
    FileUtils.mkdir_p(File.join(dir, "Cellar", "dev-core", "0.9.16"))
    File.symlink(File.join(dir, "Cellar", "dev-core", "0.9.16"), File.join(dir, "opt", "dev-core"))

    When
    _out, _err, status = run_upgrade_step(bin)

    Then
    status.success?
    calls(dir) == ["update", "reinstall d3mlabs/d3mlabs/dev"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Upgrade dev fails on any other brew error, with brew's words" do
    Given "a brew whose update fails for a reason that is not a lock"
    dir = Dir.mktmpdir("dev-up-action-")
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "brew"), "#!/bin/sh\necho 'fatal: unable to access github.com' >&2\nexit 1\n")
    File.chmod(0o755, File.join(bin, "brew"))

    When
    _out, err, status = Open3.capture3({ "PATH" => "#{bin}:#{ENV.fetch("PATH")}", "BREW_WAIT_SECONDS" => "0" }, "bash", "-e", "-o", "pipefail", "-c", step_script("Upgrade dev"))

    Then
    !status.success?
    err.include?("fatal: unable to access github.com")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The named step as the action declares it.
  def step(name)
    YAML.safe_load(File.read(ACTION)).fetch("runs").fetch("steps").find { |s| s["name"] == name }
  end

  # A `dev` that records its argv, one line per call, to %<calls>s.
  def fake_dev(dir)
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(dir, "calls"), "")
    File.write(File.join(bin, "dev"), "#!/bin/sh\necho \"$*\" >> \"#{File.join(dir, "calls")}\"\n")
    File.chmod(0o755, File.join(bin, "dev"))
    bin
  end

  test "the action takes an `args` input and hands it to the `dev up` step through its env" do
    Expect "an optional, empty-by-default `args` input, bound to the step's DEV_UP_ARGS"
    action = YAML.safe_load(File.read(ACTION))
    action.fetch("inputs").fetch("args") == { "description" => action.dig("inputs", "args", "description"), "required" => false, "default" => "" }
    step("dev up").fetch("env").fetch("DEV_UP_ARGS") == "${{ inputs.args }}"
  end

  test "dev up runs with #{given}" do
    Given "a dev on PATH and DEV_UP_ARGS=#{args.inspect}"
    dir = Dir.mktmpdir("dev-up-action-")
    bin = fake_dev(dir)

    When
    _out, err, status = Open3.capture3({ "PATH" => "#{bin}:#{ENV.fetch("PATH")}", "DEV_UP_ARGS" => args }, "bash", "-e", "-o", "pipefail", "-c", step("dev up").fetch("run"))

    Then "dev up is called once, with the input split into words"
    status.success?
    calls(dir) == [expected]
    err.empty?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    given                        | args                                      | expected
    "no input: the bare verb"    | ""                                        | "up"
    "one flag"                   | "--except project"                        | "up --except project"
    "several, however spaced"    | " --except project  --integration brew "  | "up --except project --integration brew"
  end
end

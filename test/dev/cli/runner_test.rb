# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile_store"
require "dev/environment_image"
require "dev/cli/runner"
require "dev/footprint"
require "support/fake_gh"
require "support/recording_publisher"
require "digest"
require "fileutils"
require "json"
require "open3"
require "stringio"
require "tempfile"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class RunnerTest < Minitest::Test
  extend T::Sig
  include SorbetHelper

  # The composition root builds every builtin for the host it is given
  # (`host_os:`): the same Mac for every test here, so the catalog and the
  # usage read the same on a laptop, the box and hosted CI.
  HOST_OS = "darwin"

  def setup
    super
    @original_env = ENV.slice("DEV_DATA_ROOT", "CI")
  end

  test "run with empty argv prints usage" do
    Given "a Runner with a dev.yml"
    out = StringIO.new
    runner = build_runner(commands: { "up" => { "run" => "./bin/up.rb", "desc" => "Setup" } }, out: out)

    When "we run with empty argv"
    runner.run([])

    Then "the root's usage is printed: the tool's invocation, the project's name, its commands, the help hint"
    out.string.include?("Usage: dev <command> [args...]")
    out.string.include?("Development commands for testproject")
    out.string.include?("up")
    out.string.include?("Setup")
    out.string.lines.last == "Run 'dev help <command>' for a command's usage.\n"
  end

  test "run with --help prints usage" do
    Given "a Runner"
    out = StringIO.new
    runner = build_runner(out: out)

    When "we run with --help"
    runner.run(["--help"])

    Then "usage is printed"
    out.string.include?("Usage: dev <command> [args...]")
  end

  test "run with -h prints usage" do
    Given "a Runner"
    out = StringIO.new
    runner = build_runner(out: out)

    When "we run with -h"
    runner.run(["-h"])

    Then "usage is printed"
    out.string.include?("Usage: dev <command> [args...]")
  end

  test "help is a command: dev help prints usage and lists itself" do
    Given "a Runner"
    out = StringIO.new
    runner = build_runner(out: out)

    When "we run the help command by name"
    runner.run(["help"])

    Then "usage is printed with help in the development flow section"
    out.string.include?("Usage: dev <command> [args...]")
    out.string.include?("help")
    out.string.include?("Show this usage")
  end

  test "usage renders the grouped sections" do
    Given "a Runner with a project command"
    out = StringIO.new
    runner = build_runner(commands: { "test" => { "run" => "rspec", "desc" => "Run tests" } }, out: out)

    When "we print usage"
    runner.run([])

    Then "the three sections render in order"
    lines = out.string.lines.map(&:chomp)
    lines.index("Project commands:") < lines.index("Environment:")
    lines.index("Environment:") < lines.index("Development flow:")
  end

  test "#{argv.inspect} prints the same root usage as bare dev" do
    Given "two Runners over the same dev.yml"
    commands = { "test" => { "run" => "rspec", "desc" => "Run tests" } }
    bare_out = StringIO.new
    out = StringIO.new

    When "running bare and with the spelling"
    build_runner(commands: commands, out: bare_out).run([])
    build_runner(commands: commands, out: out).run(argv)

    Then "one rendering"
    out.string == bare_out.string
    out.string.include?("  test         Run tests")

    Where
    argv
    ["--help"]
    ["-h"]
    ["help"]
  end

  # --- -h/--help at every node, unknown flags refused (#217) ----------------

  test "#{argv.inspect} prints the same usage as `dev help #{path.join(" ")}`: the help flag works at #{shape}" do
    Given "two Runners over the same dev.yml"
    commands = { "test" => { "run" => "rspec", "desc" => "Run tests" } }
    help_out = StringIO.new
    out = StringIO.new

    When "asking by the help command and by the flag"
    build_runner(commands: commands, out: help_out).run(["help", *path])
    build_runner(commands: commands, out: out).run(argv)

    Then "one rendering, of that node"
    out.string == help_out.string
    out.string.include?(usage_line)

    Where
    shape                         | path             | argv                                      | usage_line
    "the root"                    | []               | ["--help"]                                | "Usage: dev <command> [args...]"
    "a builtin group"             | ["deps"]         | ["deps", "--help"]                        | "Usage: dev deps <command> [args...]"
    "a builtin group, short"      | ["deps"]         | ["deps", "-h"]                            | "Usage: dev deps <command> [args...]"
    "a builtin leaf"              | ["deps", "path"] | ["deps", "path", "--help"]                | "Usage: dev deps path <target> | <integration> <target>"
    "a leaf, after a positional"  | ["deps", "path"] | ["deps", "path", "xcode", "-h"]           | "Usage: dev deps path <target> | <integration> <target>"
    "a flagged leaf, among flags" | ["cache", "gc"]  | ["cache", "gc", "--ttl", "3d", "-h"]      | "Usage: dev cache gc [args...]"
    "a global leaf in the tree"   | ["plan", "new"]  | ["plan", "new", "Carve system", "--help"] | "Usage: dev plan new <title>"
    "the help command itself"     | ["help"]         | ["help", "--help"]                        | "Usage: dev help [<command>…]"
  end

  test "#{argv.inspect} is a usage error at #{shape}: the flag, the node's usage on stderr, exit 2" do
    Given "a Runner"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running with a flag the node does not declare"
    runner.run(argv)

    Then "stderr names the flag and the node, then prints its usage; stdout stays empty"
    e = raises SystemExit
    e.status == 2
    $stderr.string.lines.first == "dev: unknown flag '#{flag}' for '#{invocation}'\n"
    $stderr.string.include?(usage_line)
    out.string.empty?

    Cleanup
    $stderr = old_stderr

    Where
    shape                     | argv                                 | flag      | invocation      | usage_line
    "the root"                | ["--bogus"]                          | "--bogus" | "dev"           | "Usage: dev <command> [args...]"
    "a builtin group"         | ["deps", "--hlep"]                   | "--hlep"  | "dev deps"      | "Usage: dev deps <command> [args...]"
    "a builtin without flags" | ["deps", "path", "xcode", "-x"]      | "-x"      | "dev deps path" | "Usage: dev deps path <target> | <integration> <target>"
    "a builtin with flags"    | ["cache", "gc", "--ttl=3d", "--tll"] | "--tll"   | "dev cache gc"  | "Usage: dev cache gc [args...]"
    "a global leaf"           | ["plan", "new", "x", "--hlep"]       | "--hlep"  | "dev plan new"  | "Usage: dev plan new <title>"
  end

  test "run with unknown command prints error to stderr and exits 1" do
    Given "a Runner"
    runner = build_runner
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run an unknown command"
    runner.run(["nonexistent"])

    Then "error mentions the command name"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("nonexistent")
    $stderr.string.include?("dev --help")

    Cleanup
    $stderr = old_stderr
  end

  test "usage lists the deps group in Environment, not the retired flat dependency verbs" do
    Given "a Runner with no project commands"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)

    When "we print usage"
    runner.run([])

    Then "deps is one row; update-deps / install-deps / check are gone"
    out.string.include?("  deps …       Manage dependencies")
    !out.string.include?("update-deps")
    !out.string.include?("install-deps")
    !out.string.match?(/^  check /)
  end

  test "the retired flat dependency verb #{name} is not found" do
    Given "a Runner"
    runner = build_runner(commands: {})
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running the flat name"
    runner.run([name])

    Then "it falls through to the not-found error"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("Command '#{name}' not found")

    Cleanup
    $stderr = old_stderr

    Where
    name
    "update-deps"
    "install-deps"
    "check"
  end

  test "usage includes both built-in and project commands" do
    Given "a Runner with project commands"
    out = StringIO.new
    runner = build_runner(commands: {
      "test" => { "run" => "rspec", "desc" => "Run tests" },
      "up" => { "run" => "./bin/up.rb", "desc" => "Setup" },
    }, out: out)

    When "we print usage"
    runner.run([])

    Then "all commands appear"
    out.string.include?("deps …")
    out.string.include?("test")
    out.string.include?("up")
  end

  test "up is a builtin even when the project defines no up command" do
    Given "a Runner with no project commands"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)

    When "we print usage"
    runner.run([])

    Then "up is listed as the builtin dependency install"
    out.string.include?("up")
    out.string.include?("Install locked deps and bring the build container up")
  end

  test "a project up command keeps the builtin slot's section with its own desc" do
    Given "a Runner whose dev.yml overrides up"
    out = StringIO.new
    runner = build_runner(commands: { "up" => { "run" => "./bin/up.rb", "desc" => "Project setup" } }, out: out)

    When "we print usage"
    runner.run([])

    Then "the override's description wins"
    out.string.include?("Project setup")
    !out.string.include?("Install locked deps and bring the build container up")
  end

  test "usage includes the cd builtin" do
    Given "a Runner with no project commands"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)

    When "we print usage"
    runner.run([])

    Then "cd is listed"
    out.string.include?("cd")
    out.string.include?("Jump to a checkout")
  end

  test "usage includes the clone builtin" do
    Given "a Runner with no project commands"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)

    When "we print usage"
    runner.run([])

    Then "clone is listed"
    out.string.include?("clone")
    out.string.include?("Clone a GitHub repo")
  end

  test "the container group is registered with every verb when the lock pins an image" do
    Given "a Runner over a checkout whose lock pins an image"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out, root: pinned_root("myapp-linux"))

    When "we print usage, then the group's usage"
    runner.run([])
    top = out.string.dup
    out.truncate(0)
    out.rewind
    runner.run(["container"])

    Then "the noun is listed at the top and its verbs inside"
    top.include?("container")
    %w[up down reset status exec].all? { |verb| out.string.lines.any? { |l| l.strip.start_with?(verb) } }
  end

  test "the container group is registered when the lock pins an image, with no build block at all (dev#307)" do
    Given "a Runner over a checkout whose lock pins two images"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out, root: pinned_root("snappy-linux", "snappy-server"))

    When "we print usage"
    runner.run([])

    Then "the noun is listed, and down beside it; no engine was resolved for a listing"
    0 * Dev::ContainerEngine.resolve
    out.string.include?("container")
    out.string.lines.any? { |l| l.strip.start_with?("down ") }
  end

  test "#{name} is not registered when the lock pins no image" do
    Given "a Runner over a checkout pinning no image"
    runner = build_runner(commands: {})
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we invoke the absent command"
    runner.run(argv)

    Then "it is not found"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?(name)

    Cleanup
    $stderr = old_stderr

    Where
    name        | argv
    "container" | ["container", "status"]
    "down"      | ["down"]
  end

  test "build, run and package are registered in Lifecycle iff the project declares targets" do
    Given "a Runner over a project with two targets, and one without"
    out = StringIO.new
    with_targets = build_runner(out: out, targets: {
      "rspock" => { "desc" => "The gem", "builder" => "true" },
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
    })
    without = StringIO.new
    build_runner(out: without).run([])

    When "we print usage, then build's own"
    with_targets.run([])
    root_usage = out.string.dup
    out.truncate(0)
    out.rewind
    with_targets.run(["help", "build"])

    Then "the verbs sit in the Lifecycle section, build's usage spells the positional and the one-value rule; the other project has none"
    root_usage.include?("Lifecycle:")
    root_usage.lines.any? { |l| l.strip.start_with?("build ") }
    root_usage.lines.any? { |l| l.strip.start_with?("run ") }
    root_usage.lines.any? { |l| l.strip.start_with?("package ") }
    out.string.include?("Usage: dev build [<target>]\n")
    out.string.include?("Arguments:\n  <target>  the target, as `<name>[-<platform>[-<config>]]`; a partial name, or none, when it leaves one target\n")
    without.string.lines.none? { |l| l.strip.start_with?("build ", "run ", "package ") }
  end

  test "dev help run lists only the targets with a `run:`, where each would run, and spells the trailing words (dev#754)" do
    Given "a project with one runnable target among two, placed on the host"
    out = StringIO.new
    runner = build_runner(out: out, targets: {
      "rspock" => { "desc" => "The gem" },
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true", "run" => "./bin/serve" },
    })

    When
    runner.run(["help", "run"])

    Then
    out.string.include?("Usage: dev run [<target>] [-- <arg>…]\n")
    out.string.include?("<arg>")
    out.string.include?(<<~LISTING)
      Targets:
        site-dev     The site  host
        site-release The site  host
    LISTING
    out.string.lines.none? { |line| line.strip.start_with?("rspock ") }
  end

  test "dev run builds the target, then executes its `run:` at the project root with the env contract and the words after `--`, and exits with its status" do
    Given "a project whose runnable target's run: records its env and args, then exits as its first arg says"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    data_root = root / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    old_stderr = $stderr
    $stderr = StringIO.new
    (root / "bin").mkpath
    (root / "bin" / "serve.sh").write(<<~SH)
      #!/bin/sh
      printf '%s|%s|%s|%s|%s\\n' "$DEV_TARGET" "$DEV_CONFIG" "$DEV_STAGE" "$PWD" "$*" > "$DEV_STAGE/ran"
      exit "$1"
    SH
    (root / "bin" / "serve.sh").chmod(0o755)
    runner = build_runner(out: out, root: root, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true", "run" => "./bin/serve.sh" },
    })
    stage = data_root / "artifacts" / "testproject" / "site-dev" / "stage"
    ran = nil

    When "run with words the shell would split, never built before; then run again"
    runner.run(["run", "site-dev", "--", "0", "two words", "-ExecCmds=Automation RunTests"])
    ran = (stage / "ran").read
    runner.run(["run", "site-dev", "--", "3"])

    Then "the first run built the stage and saw the contract and the words whole; the second's status is dev's"
    ran == "site|dev|#{stage}|#{root.realpath}|0 two words -ExecCmds=Automation RunTests\n"
    out.string.include?("ran site-dev (./bin/serve.sh)")
    !out.string.include?("built site-dev")
    e = raises SystemExit
    e.status == 3
    $stderr.string.include?("dev: run script") && $stderr.string.include?("exited 3")

    Cleanup
    $stderr = old_stderr
  end

  test "dev test with `target:` is `dev run <target>` under the check's name: listed in Lifecycle, run through the target's `run:` with the words after `--`, exiting with its status (dev#754, dev#796)" do
    Given "a project whose tests target's run: records its args and exits as its first arg says; `test:` names it"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    data_root = root / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    old_stderr = $stderr
    $stderr = StringIO.new
    (root / "bin").mkpath
    (root / "bin" / "test.sh").write(<<~SH)
      #!/bin/sh
      printf '%s|%s\\n' "$DEV_TARGET" "$*" > "$DEV_STAGE/ran"
      exit "$1"
    SH
    (root / "bin" / "test.sh").chmod(0o755)
    runner = build_runner(out: out, root: root, targets: {
      "snappy-tests" => { "desc" => "The tests", "builder" => "true", "run" => "./bin/test.sh", "packager" => "none" },
    }, commands: { "test" => { "target" => "snappy-tests" } })
    stage = data_root / "artifacts" / "testproject" / "snappy-tests" / "stage"
    root_usage = nil
    ran = nil

    When "usage prints; `dev test -- 0 -v` runs; `dev test -- 3` exits"
    runner.run([])
    root_usage = out.string.dup
    out.truncate(0)
    out.rewind
    runner.run(["test", "--", "0", "-v"])
    ran = (stage / "ran").read
    runner.run(["test", "--", "3"])

    Then "the check sits in Lifecycle naming its target; the run saw the words; the second's status is dev's"
    root_usage.lines.any? { |line| line.strip.start_with?("test ") && line.include?("dev run snappy-tests") }
    root_usage.index("Lifecycle:") < root_usage.index("dev run snappy-tests")
    ran == "snappy-tests|0 -v\n"
    out.string.include?("ran snappy-tests (./bin/test.sh)")
    e = raises SystemExit
    e.status == 3

    Cleanup
    $stderr = old_stderr
  end

  test "dev build <target> builds what it depends_on first, each reported, then the target (dev#796)" do
    Given "app depends on lib; both record their build"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    data_root = root / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    runner = build_runner(out: out, root: root, targets: {
      "lib" => { "desc" => "The lib", "builder" => "echo lib > \"$DEV_STAGE/built\"" },
      "app" => { "desc" => "The app", "builder" => "echo app > \"$DEV_STAGE/built\"", "depends_on" => ["lib"] },
    })
    artifacts = data_root / "artifacts" / "testproject"

    When
    runner.run(["build", "app"])

    Then
    (artifacts / "lib" / "stage" / "built").read == "lib\n"
    (artifacts / "app" / "stage" / "built").read == "app\n"
    out.string == "built lib → #{artifacts / "lib" / "stage"}\nbuilt app → #{artifacts / "app" / "stage"}\n"
  end

  test "dev deps install --target and dev up --target: listed in usage, and a word naming no target is refused by the grammar before anything installs" do
    Given
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    ENV["DEV_DATA_ROOT"] = (root / "data").to_s
    out = StringIO.new
    runner = build_runner(out: out, root: root, targets: { "snappy-tests" => { "desc" => "The tests", "run" => "true", "packager" => "none" } })
    old_stderr = $stderr
    $stderr = StringIO.new

    When
    runner.run(["help", "deps", "install"])
    runner.run(["help", "up"])
    runner.run(["deps", "install", "--target", "snappy-tsts"])

    Then
    e = raises SystemExit
    e.status == 1
    out.string.scan("--target <value>").length == 2
    out.string.include?("install only what this target's dependency closure demands (repeatable)")
    $stderr.string.include?("dev: ") && $stderr.string.include?("snappy-tsts")
    !(root / ".shadowenv.d").exist?

    Cleanup
    $stderr = old_stderr
  end

  test "dev run refuses a target without `run:` by name, and under --no-build a runnable target nothing has staged: #{argv.inspect}" do
    Given
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    ENV["DEV_DATA_ROOT"] = (root / "data").to_s
    out = StringIO.new
    old_stderr = $stderr
    $stderr = StringIO.new
    runner = build_runner(out: out, root: root, targets: {
      "rspock" => { "desc" => "The gem" },
      "site" => { "desc" => "The site", "builder" => "true", "run" => "true" },
    })

    When
    runner.run(["run", *argv])

    Then
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?(refusal)

    Cleanup
    $stderr = old_stderr

    Where
    argv                   | refusal
    ["rspock"]             | "dev: target 'rspock' declares no `run:` — nothing executes it; declare `run: <command>` under the target to run one"
    ["site", "--no-build"] | "dev: `site` has no stage at"
    ["site", "--no-build"] | "`--no-build` given and nothing built it — `dev run site` without the flag builds first, or `dev build site`"
  end

  test "release is registered in Lifecycle iff the project declares one; its usage lists the release targets (dev#424)" do
    Given "a project with `release: {}`, one with `release.targets`, and one with targets but no release"
    every_build = StringIO.new
    build_runner(out: every_build, targets: {
      "rspock" => { "desc" => "The gem" },
      "site" => { "desc" => "The site", "configs" => ["release"], "builder" => "true" },
    }, commands: { "release" => {} }).run(["help", "release"])
    declared = StringIO.new
    build_runner(out: declared, targets: {
      "rspock" => { "desc" => "The gem" },
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
    }, commands: { "release" => { "targets" => ["site-release"] } }).run(["help", "release"])
    without = StringIO.new
    build_runner(out: without, targets: { "rspock" => { "desc" => "The gem" } }).run([])

    Expect "the verb takes a version, or a version and one target, and lists what a release contains; the other project has no release"
    every_build.string.include?("Usage: dev release [<version>|major|minor|patch] | <version> <target>\n")
    every_build.string.include?("Arguments:\n  <version>  the version to cut, or the part of VERSION to bump — major, minor or patch (default: patch)\n  " \
      "<target>   with a version: release this one target onto that version's release\n")
    every_build.string.include?(<<~LISTING)
      Release targets:
        rspock       The gem   host
        site-release The site  host
    LISTING
    declared.string.include?(<<~LISTING)
      Release targets:
        site-release The site  host
    LISTING
    without.string.lines.none? { |l| l.strip.start_with?("release") }
  end

  test "dev help build lists every build with its environment column" do
    Given "a Runner over a project with targets placed on the host (no image pinned)"
    out = StringIO.new
    runner = build_runner(out: out, targets: {
      "rspock" => { "desc" => "The gem" },
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
    })

    When
    runner.run(["help", "build"])

    Then
    out.string.include?(<<~LISTING)
      Targets:
        rspock       The gem   host
        site-dev     The site  host
        site-release The site  host
    LISTING
    out.string.include?("--no-build") == false
  end

  test "a build of any platform binds to its image: the image declares nothing about what it produces, so nothing refuses at load (dev#876)" do
    Given "a Linux image pinned with no word on what it builds, and a target asking it for win64"
    out = StringIO.new
    old_stderr = $stderr
    $stderr = StringIO.new
    runner = build_runner(out: out, root: pinned_root("snappy-linux"), targets: {
      "snappy-steam" => { "desc" => "The Steam client", "platforms" => ["win64"], "builder" => "true" },
    })

    When
    runner.run(["help", "build"])

    Then "nothing on stderr, and the build lists with its environment column"
    $stderr.string.empty?
    out.string.include?("snappy-steam-win64 The Steam client  snappy-linux")

    Cleanup
    $stderr = old_stderr
  end

  test "dev build <target> runs the target's build script with the env contract, into the store" do
    Given "a project whose site target's build script records its env"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    data_root = root / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    runner = build_runner(out: out, root: root, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "echo \"$DEV_TARGET $DEV_CONFIG\" > \"$DEV_STAGE/env\"" },
      "rspock" => { "desc" => "The gem" },
    })

    When
    runner.run(["build", "site-dev"])

    Then "site-dev was built into <data root>/artifacts/<project>/site-dev/stage"
    (data_root / "artifacts" / "testproject" / "site-dev" / "stage" / "env").read == "site dev\n"
    out.string == "built site-dev → #{data_root / "artifacts" / "testproject" / "site-dev" / "stage"}\n"
  end

  test "without an injected ledger the Runner builds the real one: GithubDeployments over a Gh at the project root" do
    Given "a project with a channel, a Runner given no deployments_factory, and the Gh class watched"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    (root / "dev.yml").write(YAML.dump({ "name" => "testproject",
                                         "targets" => { "site" => { "desc" => "The site", "builder" => "true" } },
                                         "commands" => { "deploy" => { "commands" => {
                                           "staging" => { "desc" => "rsync", "targets" => ["site"], "run" => "./bin/stage", "environment" => "host" },
                                         } } } }))
    out = StringIO.new
    # Built before the interaction installs: FakeGh is a Gh, so its `new` is the one being watched.
    fake = FakeGh.new(root:)

    When "we print deploy's usage"
    Dev::Cli::Runner.new(dev_yaml_path: root / "dev.yml", ui: fake_ui, out: out, host_os: HOST_OS).run(["help", "deploy"])

    Then "the ledger was built over this checkout; usage never asked the forge anything"
    (1.._) * Dev::Lifecycle::Gh.new(root: root) >> fake
    out.string.include?("staging")
  end

  test "without an injected archive the Runner builds the real one: GithubReleases over a Gh at the project root" do
    Given "a project with `release: {}`, a Runner given no releases_factory, and the Gh class watched"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    (root / "dev.yml").write(YAML.dump({ "name" => "testproject",
                                         "targets" => { "site" => { "desc" => "The site", "configs" => ["release"], "builder" => "true" } },
                                         "commands" => { "release" => {} } }))
    out = StringIO.new
    # Built before the interaction installs: FakeGh is a Gh, so its `new` is the one being watched.
    fake = FakeGh.new(root:)

    When "we print release's usage"
    Dev::Cli::Runner.new(dev_yaml_path: root / "dev.yml", ui: fake_ui, out: out, host_os: HOST_OS).run(["help", "release"])

    Then "the archive was built over this checkout; usage never asked the forge anything"
    (1.._) * Dev::Lifecycle::Gh.new(root: root) >> fake
    out.string.include?("site-release")
  end

  test "deploy is registered in Lifecycle iff the project declares a channel; its usage lists each channel's accept set and protocol" do
    Given "a project with two channels, and one with targets but none"
    out = StringIO.new
    with_channels = build_runner(out: out, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
      "rspock" => { "desc" => "The gem" },
    }, commands: {
      "deploy" => { "commands" => {
        "staging" => { "desc" => "rsync to the box", "targets" => ["site-release"], "run" => "./bin/stage", "environment" => "host" },
        "rubygems" => { "desc" => "gem push", "targets" => ["rspock"], "run" => "gem push \"$DEV_ARTIFACT\"", "environment" => "host" },
      } },
    })
    without = StringIO.new
    build_runner(out: without, targets: { "rspock" => { "desc" => "The gem" } }).run([])

    When "we print usage, then deploy's, then a channel's"
    with_channels.run([])
    root_usage = out.string.dup
    out.truncate(0)
    out.rewind
    with_channels.run(["help", "deploy"])
    deploy_usage = out.string.dup
    out.truncate(0)
    out.rewind
    with_channels.run(["help", "deploy", "staging"])

    Then "deploy's usage lists the channels and, beside them, dev's own `status`"
    root_usage.lines.any? { |l| l.strip.start_with?("deploy …") }
    without.string.lines.none? { |l| l.strip.start_with?("deploy") }
    deploy_usage.include?(<<~USAGE)
      Commands:
        rubygems     gem push                                  host
                     Accepts: rspock
                     Protocol: run: gem push "$DEV_ARTIFACT"
                     Head: pointed
        staging      rsync to the box                          host
                     Accepts: site-release
                     Protocol: run: ./bin/stage
                     Head: pointed
        status       What each channel carries and from where
    USAGE
    out.string.include?("Runs on the host.\nAccepts: site-release\nProtocol: run: ./bin/stage\nHead: pointed\n")
    out.string.include?("--allow-stale")
    out.string.include?("--dry-run")
  end

  test "dev deploy <channel> ships the stored artifact through the channel's run: line with the artifact env, never building" do
    Given "a project whose channel script records its env, and a packaged artifact in the store"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    outside = Pathname.new(Dir.mktmpdir("runner-test-"))
    @tmp_roots.push(outside)
    data_root = outside / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    gh = FakeGh.new.resolving("d3mlabs/testproject")
      .answers(["api", "-X", "POST", "--input", "-", "repos/d3mlabs/testproject/deployments"], with: { "id" => 9, "created_at" => "2026-11-05T17:02:11Z" })
      .answers(["api", "-X", "POST", "--input", "-", "repos/d3mlabs/testproject/deployments/9/statuses"], with: { "state" => "success" })
    runner = build_runner(out: out, ui: Dev::NoUi.new(out: out), root: root, gh: gh, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "echo site > \"$DEV_STAGE/index.html\"" },
    }, commands: {
      "deploy" => { "commands" => {
        "staging" => { "targets" => ["site-release"], "run" => "echo \"$DEV_CHANNEL $DEV_BUILD $DEV_ARTIFACT\" >> \"#{outside}/shipped\"", "environment" => "host" },
      } },
    })
    commit_tree(root)
    runner.run(["package", "site-release"])
    out.truncate(0)
    out.rewind

    When "deploying; the channel's script runs on the process's streams, captured here"
    capture_subprocess_io { runner.run(["deploy", "staging"]) }

    Then "the one stored config shipped on the testing track; the script saw the channel, the build and the archive file; the deploy was recorded on the forge"
    archive = data_root / "artifacts" / "testproject" / "site-release" / "site-release.zip"
    (outside / "shipped").read == "staging site-release #{archive}\n"
    out.string.start_with?("Deploying staging (testing track)\n  site-release (")
    out.string.include?(": #{archive}\nShipping via run: echo")
    out.string.include?("✓ staging deployed! 1 archive (testing track), GitHub Deployment #9 → https://github.com/d3mlabs/testproject/deployments/staging\n")
    gh.posted.first.slice("environment", "auto_merge") == { "environment" => "staging", "auto_merge" => false }
    gh.posted.first["payload"]["builds"].map { |b| b["build"] } == ["site-release"]
    gh.posted.last["state"] == "success"
  end

  test "dev deploy --release V with no channel fans out over every channel from the release's verified archives, on the live track, recorded against the tag (dev#425)" do
    Given "a project with two channels, a release of both builds on the forge, and a forge that takes two records"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    Open3.capture2e("git", "-C", root.to_s, "init", "-q")
    outside = Pathname.new(Dir.mktmpdir("runner-test-"))
    @tmp_roots.push(outside)
    data_root = outside / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    release_json = JSON.generate({
      "stamp" => Dev::Lifecycle::Manifest::Stamp.now(dev_version: "0.7.2", now: Time.utc(2026, 11, 6, 12)).to_json_hash,
      "tag" => "v1.2.0", "sha" => "3f2a1c9d8e7b4455",
      "archives" => [
        { "build" => "site-release", "name" => "site-release-1.2.0.zip", "sha256" => Digest::SHA256.hexdigest("site"), "build_id" => "1.2.0+3f2a1c9d8e7b" },
        { "build" => "rspock", "name" => "rspock-1.2.0.gem", "sha256" => Digest::SHA256.hexdigest("gem"), "build_id" => "1.2.0+3f2a1c9d8e7b" },
      ],
    })
    gh = FakeGh.new.resolving("d3mlabs/testproject")
      .answers(["release", "view", "v1.2.0"], with: { "url" => "https://github.com/d3mlabs/testproject/releases/tag/v1.2.0", "isDraft" => false })
      .answers(["release", "view", "v1.2.0"], with: { "url" => "https://github.com/d3mlabs/testproject/releases/tag/v1.2.0", "isDraft" => false })
      .serves("v1.2.0", "release.json" => release_json, "site-release-1.2.0.zip" => "site", "rspock-1.2.0.gem" => "gem")
    [9, 10].each do |id|
      gh.answers(["api", "-X", "POST", "--input", "-", "repos/d3mlabs/testproject/deployments"], with: { "id" => id, "created_at" => "2026-11-05T17:02:11Z" })
      gh.answers(["api", "-X", "POST", "--input", "-", "repos/d3mlabs/testproject/deployments/#{id}/statuses"], with: { "state" => "success" })
    end
    runner = build_runner(out: out, ui: Dev::NoUi.new(out: out), root: root, gh: gh, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
      "rspock" => { "desc" => "The gem" },
    }, commands: {
      "deploy" => { "commands" => {
        "staging" => { "targets" => ["site-release"], "run" => "echo \"$DEV_CHANNEL $DEV_TRACK $DEV_RELEASE_VERSION $DEV_ARTIFACT\" >> \"#{outside}/shipped\"", "environment" => "host" },
        "rubygems" => { "targets" => ["rspock"], "run" => "echo \"$DEV_CHANNEL $DEV_TRACK $DEV_RELEASE_VERSION $DEV_ARTIFACT\" >> \"#{outside}/shipped\"", "environment" => "host" },
      } },
    })

    When "deploying; the channels' scripts run on the process's streams, captured here"
    capture_subprocess_io { runner.run(["deploy", "--release", "1.2.0"]) }

    Then "nothing was packaged here; each channel shipped its archive from .releases/v1.2.0/ live; both records name the tag"
    releases = data_root / "artifacts" / "testproject" / ".releases" / "v1.2.0"
    (outside / "shipped").read == "staging live 1.2.0 #{releases / "site-release-1.2.0.zip"}\nrubygems live 1.2.0 #{releases / "rspock-1.2.0.gem"}\n"
    !(data_root / "artifacts" / "testproject" / "site-release").exist?
    out.string.lines.first == "deploy staging --release 1.2.0\n"
    out.string.lines.last == "✓ v1.2.0 shipped to 2 channels: staging, rubygems\n"
    gh.posted.select { |body| body.key?("ref") }.map { |body| [body["environment"], body["ref"], body["payload"]["track"], body["production_environment"]] } ==
      [["staging", "v1.2.0", "live", true], ["rubygems", "v1.2.0", "live", true]]
  end

  test "dev deploy status reads each channel's latest deployment from the forge" do
    Given "a project with a channel, and a forge holding one deployment for it"
    out = StringIO.new
    gh = FakeGh.new.resolving("d3mlabs/testproject")
      .answers(["api", "repos/d3mlabs/testproject/deployments?environment=staging&per_page=1"], with: [{
        "id" => 9, "ref" => "0123456789ab", "created_at" => "2026-11-05T17:02:11Z",
        "payload" => { "schema" => 1, "track" => "testing", "builds" => [{ "build" => "site-release", "build_id" => "0.0.0+0123456789ab" }] },
      }])
      .answers(["api", "repos/d3mlabs/testproject/deployments/9/statuses?per_page=1"], with: [{ "state" => "success", "description" => "run: ./bin/stage" }])
    runner = build_runner(out: out, gh: gh, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
    }, commands: {
      "deploy" => { "commands" => { "staging" => { "targets" => ["site-release"], "run" => "./bin/stage", "environment" => "host" } } },
    })

    When
    runner.run(["deploy", "status"])

    Then
    out.string == <<~OUT
      staging  ✓ testing from 0123456789ab at 2026-11-05 17:02 UTC — run: ./bin/stage
               site-release (0.0.0+0123456789ab)
    OUT
  end

  test "a channel the lock contributes is a deploy child without a run: line when declared; undeclared, it is a footer on deploy's usage, never a channel (dev#422, dev#552)" do
    Given "a lock contributing steam and brew publishers, and a project declaring steam without run: beside a script channel"
    steam = RecordingPublisher.new
    brew = RecordingPublisher.new
    out = StringIO.new
    configured = build_runner(out: out, targets: {
      "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" },
      "rspock" => { "desc" => "The gem" },
    }, commands: {
      "deploy" => { "commands" => {
        "staging" => { "desc" => "rsync to the box", "targets" => ["site-release"], "run" => "./bin/stage", "environment" => "host" },
        "steam" => { "desc" => "Steam depots", "targets" => ["site-release"] },
      } },
    })
    undeclared_out = StringIO.new
    undeclared = build_runner(out: undeclared_out, targets: { "rspock" => { "desc" => "The gem" } })
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we print deploy's usage for the first; the second has no deploy to describe"
    configured.run(["help", "deploy"])
    undeclared.run(["help", "deploy"])

    Then "the declared one keeps its targets: and desc over the integration's protocol, and the footer names brew; " \
         "a project declaring no channel has no `deploy` verb"
    _ * Dev::Deps::Registry.publishers >> { "steam" => steam, "brew" => brew }
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("unknown command 'deploy'")
    out.string.include?(<<~USAGE)
      Commands:
        staging      rsync to the box                          host
                     Accepts: site-release
                     Protocol: run: ./bin/stage
                     Head: pointed
        status       What each channel carries and from where
        steam        Steam depots                              host
                     Accepts: site-release
                     Protocol: publisher: steam
                     Head: pointed

      Also available from dependencies.rb, not declared under `deploy:` in dev.yml: brew
    USAGE
    !undeclared_out.string.include?("steam")

    Cleanup
    $stderr = old_stderr
  end

  test "a deploy child with neither run: nor a publisher the lock contributes binds with its fault: every other verb runs, help names the fault, and only `deploy <channel>` refuses (dev#509)" do
    Given "a project declaring steam without run: over a lock pinning nothing — dev ships the steam publisher, the lock reaches it with no pin"
    out = StringIO.new
    runner = build_runner(out: out, targets: { "rspock" => { "desc" => "The gem" } }, commands: {
      "deploy" => { "commands" => { "steam" => { "desc" => "Steam depots", "targets" => ["rspock"] } } },
    })
    old_stderr = $stderr
    $stderr = StringIO.new

    When "help runs, then the channel is asked to ship"
    runner.run(["help", "deploy"])
    runner.run(["deploy", "steam"])

    Then "help listed it, protocol-less, and the deploy was refused with the protocol message — load itself said nothing"
    e = raises SystemExit
    e.status == 1
    out.string.include?("steam        Steam depots")
    out.string.include?("Protocol: publisher: steam — deps.lock pins no `steam`")
    $stderr.string.include?("dev: channel 'deploy steam' has no protocol: it declares no `run:` and deps.lock pins no `steam`")
    $stderr.string.include?("depend on one in dependencies.rb and `dev deps update`, or declare `run:`")
    $stderr.string.lines.count { |line| line.include?("has no protocol") } == 1

    Cleanup
    $stderr = old_stderr
  end

  test "a deploy child whose publisher takes another artifact kind than its target packages binds with that fault at load: help names it, `deploy <channel>` refuses with the packager to declare (dev#552)" do
    Given "a lock contributing a gem-taking rubygems publisher, and a project declaring rubygems over a target packaged as the default archive"
    rubygems = RecordingPublisher.new(takes: [Dev::Lifecycle::ArtifactKind::Gem])
    out = StringIO.new
    runner = build_runner(out: out, targets: { "rspock" => { "desc" => "The gem" } }, commands: {
      "deploy" => { "commands" => { "rubygems" => { "desc" => "rubygems.org", "targets" => ["rspock"] } } },
    })
    old_stderr = $stderr
    $stderr = StringIO.new

    When "help runs, then the channel is asked to ship"
    runner.run(["help", "deploy"])
    runner.run(["deploy", "rubygems"])

    Then "help carries the cause on the Protocol line; the deploy was refused before anything built, naming the fix"
    _ * Dev::Deps::Registry.publishers >> { "rubygems" => rubygems }
    e = raises SystemExit
    e.status == 1
    out.string.include?("Protocol: publisher: rubygems — rspock packages an archive, rubygems takes gem")
    $stderr.string.include?("dev: channel 'deploy rubygems' takes gem (.gem); its target rspock packages an archive (`packager: archive`) — " \
      "declare `packager: rubygem` on the target, or `packager: { as-is: { kind: gem } }` when the build already writes a gem")
    rubygems.calls == []

    Cleanup
    $stderr = old_stderr
  end

  test "a rubygem target reaches the bundler locker as a gem target, its groups the closure's when the lock is in step and its own deps: when not (dev#941): #{what}" do
    Given "a lock, and a gem target consuming the runtime group through a tooling target it depends on"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new(pins.map do |name, integration, group|
      Dev::Deps::Dependency.new(name:, integration:, group:, version: "1.0.0", hash: nil, metadata: {})
    end))
    runner = build_runner(root:, targets: {
      "rspock" => { "desc" => "The gem", "packager" => { "rubygem" => { "files" => ["lib"] } }, "deps" => ["runtime"], "depends_on" => ["tooling"] },
      "tooling" => { "desc" => "Tooling", "packager" => "none", "deps" => ["project"], "exports" => ["tools"] },
    })
    old_stderr = $stderr
    $stderr = StringIO.new

    When
    runner.run(["help"])

    Then
    1 * Dev::Deps::Registry.lockers(project_root: root, gem_targets: [
      Dev::Deps::GemTarget.new(
        spec: Dev::Lifecycle::PackagerSpec::Rubygem.new(name: "rspock", files: Dev::Lifecycle::FileSelection.parse(["lib"])),
        target: "rspock", summary: "The gem", groups:,
      ),
    ]) >> {}

    Cleanup
    $stderr = old_stderr

    Where
    what                | pins | groups
    "the lock in step"  | [["ruby", :ruby, :project], ["zeitwerk", :bundler, :runtime], ["rake", :bundler, :tools]] | [:runtime, :project, :tools]
    "the lock behind"   | [["ruby", :ruby, :project]] | [:runtime]
  end

  test "a target's deps: naming a group the lock does not declare is reported at load and left unbound, so dev deps update stays reachable (dev#795, dev#824)" do
    Given "a lock pinning in project and shell, a target naming style — the group dependencies.rb just grew"
    out = StringIO.new
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :project, version: "4.0.6", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "shellcheck", integration: :brew, group: :shell, version: "0.10.0", hash: nil, metadata: {}),
    ]))
    runner = build_runner(
      out: out, root: root,
      targets: { "snappy-tests" => { "run" => "./bin/test.sh", "deps" => ["style"], "packager" => "none" } },
      commands: { "up" => { "run" => "./bin/setup.rb" } },
    )
    old_stderr = $stderr
    $stderr = StringIO.new

    When "deps update's usage is asked for, then the target is named"
    runner.run(["deps", "update", "--help"])
    runner.run(["deps", "install", "--target", "snappy-tests"])

    Then "the group is named on stderr with the lock's groups, the relock is served, and the target is refused through the unbound graph"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev: targets.snappy-tests.deps names group 'style', which the lock does not declare " \
      "(the groups are: project, build, shell)")
    out.string.include?("Usage: dev deps update")
    $stderr.string.include?("dev: the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")

    Cleanup
    $stderr = old_stderr
  end

  test "a target's deps: naming a group held only in another environment is reported at load and left unbound, so dev deps update stays reachable (dev#879)" do
    Given "a lock whose editor group is the Mac host's alone, and a host-placed linux64 target naming it"
    out = StringIO.new
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :project, version: "4.0.6", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(
        name: "UnrealEngineMac", integration: :gh, version: "5.8-mac-1", hash: nil,
        placement: Dev::Deps::Placement.new(group: :editor, environments: [Dev::Deps::Environment::Host.new(os: :darwin)]),
        metadata: { "repo" => "d3mlabs/ue" },
      ),
    ]))
    runner = build_runner(
      out: out, root: root,
      targets: {
        "cellbound-3d-editor" => {
          "platforms" => ["linux64"], "environment" => "host", "run" => "./bin/editor.sh", "deps" => ["editor"], "packager" => "none",
        },
      },
      commands: { "up" => { "run" => "./bin/setup.rb" } },
    )
    old_stderr = $stderr
    $stderr = StringIO.new

    When "deps update's usage is asked for, then the target is named"
    runner.run(["deps", "update", "--help"])
    runner.run(["deps", "install", "--target", "cellbound-3d-editor"])

    Then "the group and its holder are named on stderr, the relock is served, and the target is refused through the unbound graph"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev: `cellbound-3d-editor-linux64`: `deps:` names `editor`, which exists only in `host :darwin` — " \
      "the target is placed in `host :linux`")
    out.string.include?("Usage: dev deps update")
    $stderr.string.include?("dev: the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")

    Cleanup
    $stderr = old_stderr
  end

  test "a closure whose pip pins have no python is reported at load and left unbound, so dev deps update stays reachable (dev#824)" do
    Given "a lock with the python in project and clang-format in style, a target naming style alone"
    out = StringIO.new
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "python", integration: :python, group: :project, version: "3.12.4", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "clang-format", integration: :pip, group: :style, version: "19.1.0", hash: nil, metadata: {}),
    ]))
    runner = build_runner(
      out: out, root: root,
      targets: { "snappy-format" => { "run" => "./bin/format.sh", "deps" => ["style"], "packager" => "none" } },
      commands: { "up" => { "run" => "./bin/setup.rb" } },
    )
    old_stderr = $stderr
    $stderr = StringIO.new

    When "deps update's usage is asked for, then the target is named"
    runner.run(["deps", "update", "--help"])
    runner.run(["deps", "install", "--target", "snappy-format"])

    Then "the missing interpreter is named on stderr with the remedy, the relock is served, and the target is refused through the unbound graph"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev: targets.snappy-format consumes group 'style', whose pip pins install under a `python` pin")
    $stderr.string.include?("the lock's python is in 'project': declare the python in 'style', or add 'project' to `deps:`")
    out.string.include?("Usage: dev deps update")
    $stderr.string.include?("dev: the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")

    Cleanup
    $stderr = old_stderr
  end

  test "a depends_on: edge admitting several targets, closing a cycle, or crossing to a platform its environment cannot run, fails at load: #{fault}" do
    Given
    out = StringIO.new
    runner = build_runner(out: out, targets: targets, commands: { "up" => { "run" => "./bin/setup.rb" } })
    old_stderr = $stderr
    $stderr = StringIO.new

    When
    runner.run([])

    Then
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?(refusal)

    Cleanup
    $stderr = old_stderr

    Where
    fault                | targets | refusal
    "an ambiguous edge"  | { "snappy-editor" => { "platforms" => ["linux64", "macos"], "builder" => "true" }, "snappy-tests" => { "run" => "t", "depends_on" => ["snappy-editor"], "packager" => "none" } } | "dev: targets.snappy-tests.depends_on: 'snappy-editor' omits a declared axis"
    "a cycle"            | { "a" => { "builder" => "true", "depends_on" => ["b"] }, "b" => { "builder" => "true", "depends_on" => ["a"] } } | "dev: `depends_on:` forms a cycle: a → b → a"
    "a cross edge the host cannot run (dev#878)" | { "pak-tool" => { "platforms" => ["linux64"], "builder" => "true" }, "app" => { "platforms" => ["win64"], "builder" => "true", "depends_on" => ["pak-tool-linux64"] } } | "dev: `app-win64` depends on `pak-tool-linux64` across platforms, and the win64 host, where `app-win64` builds, does not execute linux64"
  end

  test "a bare depends_on: name from a target with a platform is the same-platform target, so the flat form builds each platform's own (dev#878)" do
    Given "lib and app over two platforms, app on lib by its bare name"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    data_root = root / "data"
    ENV["DEV_DATA_ROOT"] = data_root.to_s
    out = StringIO.new
    runner = build_runner(out: out, root: root, targets: {
      "lib" => { "desc" => "Lib", "platforms" => ["linux64", "macos"], "builder" => "echo lib > \"$DEV_STAGE/built\"" },
      "app" => { "desc" => "App", "platforms" => ["linux64", "macos"], "builder" => "echo app > \"$DEV_STAGE/built\"", "depends_on" => ["lib"] },
    })

    When
    runner.run(["build", "app-macos"])

    Then "the macos lib is built first, and nothing of linux64"
    artifacts = data_root / "artifacts" / "testproject"
    out.string == "built lib-macos → #{artifacts / "lib-macos" / "stage"}\nbuilt app-macos → #{artifacts / "app-macos" / "stage"}\n"
  end

  # dev#689: the installed dev predates every grammar change dev's own
  # checkout makes to its dev.yml, and runs `dev up` on it before the
  # checkout's dev can; in any project an older dev `dev up`s a newer
  # dev.yml. A `targets:` this dev cannot read therefore stops the lifecycle
  # verbs, naming the key, and nothing else.
  test "a `targets:` this dev cannot read registers #{verb} as a refusing stand-in: the tree loads, help names the fault, and the verb refuses with the key (dev#689)" do
    Given "dev's own dev.yml, one archive option ahead of this dev"
    out = StringIO.new
    runner = build_runner(
      name: "dev",
      out: out,
      targets: { "dev-core" => { "desc" => "The org-blank tool", "packager" => { "archive" => { "files" => ["bin", "lib"], "level" => 9 } } } },
      commands: {
        "up" => { "desc" => "Setup dev environment", "run" => "./bin/setup.rb" },
        "test" => { "desc" => "Run this repo's tests", "run" => "./bin/test.rb" },
        "deploy" => { "commands" => { "brew" => { "desc" => "Point the tap at a release", "targets" => ["dev-core"] } } },
        "release" => { "desc" => "Cut a release" },
      },
    )
    old_stderr = $stderr
    $stderr = StringIO.new

    When "the root usage prints, then the verb is asked for"
    runner.run([])
    runner.run([verb])

    Then "load said nothing; the project commands list; the four verbs list under Lifecycle carrying the fault; the verb refused under the dev: prefix, naming the key and the way out"
    e = raises SystemExit
    e.status == 1
    out.string.include?("Development commands for dev")
    out.string.include?("  up           Setup dev environment")
    out.string.include?("  test         Run this repo's tests")
    out.string.include?("Lifecycle:")
    %w[build run package deploy release].all? do |listed|
      out.string.lines.any? { |line| line.start_with?("  #{listed} ") && line.include?("Refused: this dev cannot read dev.yml `targets:`") }
    end
    refusals = $stderr.string.lines.grep(/^dev: /)
    refusals.size == 1
    refusals.first.include?("dev.yml `targets:` is not readable by this dev (#{Dev::Version.current})")
    refusals.first.include?("target 'dev-core': archive takes format, split, vendor, files, not level")
    refusals.first.include?("`dev up` upgrades dev")

    Cleanup
    $stderr = old_stderr

    Where
    verb
    "build"
    "run"
    "package"
    "deploy"
    "release"
  end

  test "a `targets:` this dev cannot read registers only the verbs the declaration implies: build, run and package alone without deploy: or release: entries" do
    Given
    out = StringIO.new
    runner = build_runner(out: out, targets: { "snappy" => { "platforms" => ["win64"], "packager" => { "archive" => { "level" => 9 } } } })
    old_stderr = $stderr
    $stderr = StringIO.new

    When
    runner.run([])
    runner.run(["deploy"])

    Then "build, run and package list; deploy is not found, as in any project without channels"
    e = raises SystemExit
    e.status == 1
    out.string.lines.any? { |line| line.start_with?("  build ") }
    out.string.lines.any? { |line| line.start_with?("  run ") }
    out.string.lines.any? { |line| line.start_with?("  package ") }
    out.string.lines.none? { |line| line.start_with?("  deploy ", "  release ") }
    $stderr.string.include?("Command 'deploy' not found")

    Cleanup
    $stderr = old_stderr
  end

  test "`dev deps update` under a `targets:` this dev cannot read refuses with the fault instead of rendering the project's Gemfile without its gem (dev#941)" do
    Given "a gem repository whose target name this dev refuses, with a manifest to lock"
    out = StringIO.new
    runner = build_runner(out: out, targets: { "ast_transform" => { "packager" => { "rubygem" => { "files" => ["/lib"] } } } })
    root = @tmp_roots.fetch(-1)
    (root / "dependencies.rb").write("Dev::Deps.define do\n  group :test do\n    gem \"minitest\"\n  end\nend\n")
    old_stderr = $stderr
    $stderr = StringIO.new

    When
    runner.run(["deps", "update"])

    Then "the refusal names the target and the way out, and no Gemfile is written"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?(%(target "ast_transform": a target name is lower-case alphanumeric segments joined by single dashes))
    $stderr.string.include?("fix the declaration, or upgrade dev")
    !(root / "Gemfile").exist?

    Cleanup
    $stderr = old_stderr
  end

  test "the faulted verb's refusal is its own typed error, a RuntimeError the CLI boundary reports as a clean dev: line" do
    Given
    fault = Dev::Cli::LifecycleFault.new(refusal: ArgumentError.new("target 't': archive takes format, not files"), verbs: ["build", "package"])
    command = Dev::Cli::Builtins::FaultedVerbCommand.new(verb: "build", fault: fault)

    When
    command.call(args: no_args, context: Dev::Cli::ExecutionContext.new(ui: fake_ui))

    Then
    error = raises(Dev::Cli::Builtins::FaultedVerbCommand::LifecycleFaultError)
    error.message.include?("target 't': archive takes format, not files")
    error.message.include?("`dev build` cannot run")
  end

  test "a declared `deploy: gh` channel binds to dev's gh publisher with no pin at all: the destination is the project's own releases, reached by declaring it (dev#655)" do
    Given "a project declaring gh without run: over no lock"
    out = StringIO.new
    runner = build_runner(out: out, targets: { "rspock" => { "desc" => "The gem" } }, commands: {
      "deploy" => { "commands" => { "gh" => { "desc" => "Series tags", "targets" => ["rspock"] } } },
    })

    When
    runner.run(["help", "deploy"])

    Then "bound, pointed, no fault"
    out.string.include?(<<~USAGE)
      Commands:
        gh           Series tags                               host
                     Accepts: rspock
                     Protocol: publisher: gh
                     Head: pointed
    USAGE
    !out.string.include?("pins no")
  end

  test "a declared `deploy: runners` channel binds to dev's fleet publisher with no pin, lending deploy its `--wait`; a project without the channel hears nothing of it (dev#1084)" do
    Given "a fleet repo declaring runners over its fleet target, and a project with another channel only"
    out = StringIO.new
    runner = build_runner(out: out, targets: { "fleet" => { "desc" => "The fleet", "builder" => "fleet" } }, commands: {
      "deploy" => { "commands" => { "runners" => { "desc" => "Converge the hosts", "targets" => ["fleet"] } } },
    })
    without = StringIO.new
    build_runner(out: without, targets: { "rspock" => { "desc" => "The gem" } }, commands: {
      "deploy" => { "commands" => { "gh" => { "desc" => "Series tags", "targets" => ["rspock"] } } },
    }).run(["help", "deploy"])

    When
    runner.run(["help", "deploy"])
    deploy_usage = out.string.dup
    out.truncate(0)
    out.rewind
    runner.run(["help", "deploy", "runners"])

    Then "bound, pointed, no fault; the publisher's flag on the channel's verb; nothing of it elsewhere"
    deploy_usage.include?(<<~USAGE)
      Commands:
        runners      Converge the hosts                        host
                     Accepts: fleet
                     Protocol: publisher: runners
                     Head: pointed
    USAGE
    out.string.include?("--wait")
    without.string.lines.none? { |l| l.strip.start_with?("runners") }
    !without.string.include?("publisher: runners")
    !without.string.include?("--wait")
  end

  test "the `fleet` group, with `init`, is registered iff a target declares `builder: fleet`: the workflow its deploy dispatches is the fleet repo's alone (dev#1084)" do
    Given
    out = StringIO.new
    fleet = build_runner(out: out, targets: { "fleet" => { "desc" => "The fleet", "builder" => "fleet" } })
    without = StringIO.new
    build_runner(out: without, targets: { "rspock" => { "desc" => "The gem" } }).run([])

    When
    fleet.run([])
    root_usage = out.string.dup
    out.truncate(0)
    out.rewind
    fleet.run(["help", "fleet"])

    Then
    root_usage.lines.any? { |l| l.strip.start_with?("fleet …") }
    out.string.include?("init")
    out.string.include?("Write or update the fleet workflow stub `dev deploy runners` dispatches on each host")
    without.string.lines.none? { |l| l.strip.start_with?("fleet") }
  end

  test "the `ci` group, with `lint`, is every project's: an adopter declares nothing to have its runs-on held against its owner's fleet (dev#1085)" do
    Given
    out = StringIO.new
    runner = build_runner(out: out, targets: { "rspock" => { "desc" => "The gem" } })

    When
    runner.run([])
    root_usage = out.string.dup
    out.truncate(0)
    out.rewind
    runner.run(["help", "ci"])

    Then
    root_usage.lines.any? { |l| l.strip.start_with?("ci …") }
    out.string.include?("lint")
    out.string.include?("Check the workflows' runs-on against the pools of this repo's fleet")
  end

  test "the gh channel a project declares is asked at `dev package`: a self-contained tree selected without its lock is refused naming the channel, and no artifact lands (dev#676)" do
    Given "a checkout carrying ai-flow's tree, a files: list leaving deps.lock out, and deploy: gh accepting the target"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    (root / "exe").mkpath
    (root / "exe/ai-flow").write("#!/usr/bin/env ruby\n")
    (root / "dependencies.rb").write("Dev::Deps.define { ruby \"4.0.6\", tap: \"d3mlabs/d3mlabs\" }\n")
    (root / "deps.lock").write("ruby:\n  ruby:\n    group: project\n    version: 4.0.6\n")
    outside = Pathname.new(Dir.mktmpdir("runner-test-"))
    @tmp_roots.push(outside)
    ENV["DEV_DATA_ROOT"] = (outside / "data").to_s
    # The checkout's lock was never installed on this machine, and `package`
    # runs under the staleness guard: a workstation warns and goes on, CI
    # refuses the verb before the channel is asked. The refusal under test
    # is the channel's, so the guard reads the workstation posture.
    ENV.delete("CI")
    out = StringIO.new
    runner = build_runner(out: out, ui: Dev::NoUi.new(out: out), root: root, targets: {
      "ai-flow" => { "desc" => "The dispatcher", "packager" => { "archive" => { "files" => ["/exe", "/dependencies.rb"] } } },
    }, commands: {
      "deploy" => { "commands" => { "gh" => { "desc" => "Series tags", "targets" => ["ai-flow"] } } },
    })
    commit_tree(root)
    old_stderr = $stderr
    $stderr = StringIO.new

    When
    runner.run(["package", "ai-flow"])

    Then "the refusal names the channel and the lock; the store holds no artifact for the build"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev: channel 'gh' refuses the tree as it would ship: it ships dependencies.rb without deps.lock")
    out.string == ""
    !(outside / "data" / "artifacts" / "testproject" / "ai-flow" / "ai-flow.zip").exist?

    Cleanup
    $stderr = old_stderr
  end

  test "runner is ungated: every project catalog lists it" do
    Given "a Runner with a plain dev.yml (no runner block — the key is retired)"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)

    When "we print usage, then the runner group's usage"
    runner.run([])
    runner.run(["runner"])

    Then "the runner group is listed once (the runner-setup alias is retired, #184), with up, register and status beneath"
    out.string.include?("  runner …     Converge, enroll, inspect or unenroll this host as a self-hosted runner")
    !out.string.include?("runner-setup")
    out.string.include?("Usage: dev runner <command> [args...]")
    out.string.include?("  up           Converge this machine as a runner host")
    out.string.include?("  register     Enroll this host")
    out.string.include?("  status       Inspect this host's runner enrollments")
  end

  test "a leftover dev.yml runner block warns and is ignored" do
    Given "a dev.yml still carrying the retired key"
    out = StringIO.new
    old_stderr = $stderr
    $stderr = StringIO.new
    runner = build_runner(commands: {}, runner: { "labels" => "ue-engine" }, out: out)

    When "we print usage"
    runner.run([])

    Then "the run proceeds with a retirement warning"
    $stderr.string.include?("`runner:` is retired")
    out.string.include?("  runner …     Converge, enroll, inspect or unenroll this host as a self-hosted runner")

    Cleanup
    $stderr = old_stderr
  end

  test "a project group invoked bare prints its usage, and lists as a group in the top-level usage" do
    Given "a dev.yml with a nested test group"
    out = StringIO.new
    runner = build_runner(
      commands: {
        "test" => {
          "desc" => "Test suites",
          "commands" => { "unit" => { "run" => "rspec spec/unit", "desc" => "Unit tests" } },
        },
      },
      out: out,
    )

    When "running the group bare, then the top-level usage"
    runner.run(["test"])
    runner.run([])

    Then "the group's usage renders, and the top-level marks it as a group"
    out.string.include?("Usage: dev test <command> [args...]")
    out.string.include?("  unit         Unit tests")
    out.string.include?("  test …       Test suites")
  end

  test "the deps builtin is a group: bare it prints its usage, listing update, install, check and path" do
    Given "a Runner"
    out = StringIO.new
    runner = build_runner(commands: {}, out: out)

    When "running deps bare"
    runner.run(["deps"])

    Then "the group usage renders the four leaves and nothing else"
    out.string.include?("Usage: dev deps <command> [args...]")
    rows = out.string.lines.map(&:chomp).select { |l| l.start_with?("  ") }
    rows.map { |l| l.split.first } == %w[check install path update]
    out.string.include?("  update       Resolve dependency constraints and write lockfiles")
    out.string.include?("  install      Install locked dependencies on this machine")
    out.string.include?("  check        Check dependency state freshness")
    out.string.include?("  path         Print a locked artifact's path")
  end

  test "dev complete walks the project catalog: top level, then a group's children" do
    Given "a dev.yml with a nested test group"
    out = StringIO.new
    runner = build_runner(
      commands: {
        "test" => {
          "desc" => "Test suites",
          "commands" => { "unit" => { "run" => "rspec spec/unit" }, "e2e" => { "run" => "rspec spec/e2e" } },
        },
      },
      out: out,
    )

    When "completing at the top level, then inside the group"
    runner.run(["complete"])
    top = out.string.lines.map(&:chomp)
    out.truncate(0)
    out.rewind
    runner.run(%w[complete test])
    inside = out.string.lines.map(&:chomp)

    Then "builtins, groups and project commands at the top; the group's children inside; complete and pack hidden"
    (%w[help up deps plan test] - top).empty?
    !top.include?("complete")
    !top.include?("pack")
    inside == %w[e2e unit]
  end

  test "dev pack is a hidden project builtin: callable, absent from the usage" do
    Given "a Runner over an empty dev.yml, and a directory to archive"
    out = StringIO.new
    runner = build_runner(out: out)
    install = Pathname(Dir.mktmpdir("runner-pack-"))
    (@tmp_roots ||= []).push(install)
    (install / "a.txt").write("a")
    stem = install / "out/archive"

    When "listing the usage, then packing"
    runner.run(["help"])
    usage = out.string
    out.truncate(0)
    out.rewind
    runner.run(["pack", install.to_s, "--out", stem.to_s])

    Then "the usage never names pack; the zip is written and printed"
    !usage.include?(" pack ")
    out.string == "#{stem}.zip\n"
    (install / "out/archive.zip").file?
  end

  test "dev coverage is a project builtin over the checkout's report and git: the uncovered line printed, the total last, exit 1 (dev#500)" do
    Given "a Runner over a checkout on main with a report dev test would have written, an uncovered change on a branch, and its usage listing"
    out = StringIO.new
    runner = build_runner(out: out)
    root = T.must(@tmp_roots).fetch(-1)
    (root / "lib").mkpath
    (root / "lib" / "x.rb").write("a\nb\n")
    commit_tree(root)
    Open3.capture2e("git", "-C", root.to_s, "branch", "-M", "main")
    Open3.capture2e("git", "-C", root.to_s, "checkout", "-q", "-b", "feature")
    (root / "lib" / "x.rb").write("a\nB\nc\n")
    (root / "coverage").mkpath
    (root / "coverage" / "lcov.info").write("SF:./lib/x.rb\nDA:1,1\nDA:2,0\nDA:3,1\nend_of_record\n")
    runner.run(["help"])
    listing = out.string
    out.truncate(0)
    out.rewind
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running the gate"
    runner.run(["coverage"])

    Then "the usage listed it; the one uncovered line, the summary, the total; the verdict on stderr, exit 1"
    e = raises SystemExit
    e.status == 1
    listing.include?("coverage")
    out.string.lines.first == "lib/x.rb:2\n"
    out.string.lines.last == "coverage/lcov.info: 2/3 lines (66.7%)\n"
    $stderr.string == "dev: 1 added or changed line ran under no test (listed above as path:line)\n"

    Cleanup
    $stderr = old_stderr
  end

  test "dev complete outside a project offers the projectless catalog, global commands included" do
    Given "a Runner with no dev.yml, over its real service graph"
    out = StringIO.new
    runner = Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: out, host_os: HOST_OS)

    When "completing at the top level"
    runner.run(["complete"])

    Then "help, up, runner and the global nouns are offered; project-only builtins are not"
    names = out.string.lines.map(&:chomp)
    (%w[help up runner cd clone config cred engine learnings plan skills] - names).empty?
    !names.include?("deps")
  end

  test "bare dev outside a project prints the projectless root: the global commands and the dev.yml hint" do
    Given "a Runner with no dev.yml, over its real service graph"
    out = StringIO.new
    runner = Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: out, host_os: HOST_OS)

    When "running bare"
    runner.run([])

    Then "the global commands render with their canonical descriptions, in sections, closing with the hint"
    out.string.include?("Usage: dev <command> [args...]")
    out.string.include?("Commands available outside a project")
    out.string.include?("  cd           #{Dev::Cli::Builtins::CdCommand::DESC}")
    out.string.include?("  clone        #{Dev::Cli::Builtins::CloneCommand::DESC}")
    out.string.include?("  config …     Manage dev settings")
    out.string.include?("  cred …       Resolve and store credentials")
    out.string.include?("  learnings …  The learnings read path: org knowledge cache, skill links, invariants")
    out.string.include?("  plan …       Sync Cursor plans with GitHub issues")
    out.string.include?("  skills …     Skill materialization: every channel dev links into an agent's discovery roots")
    out.string.include?("  runner …     Converge, enroll, inspect or unenroll this host as a self-hosted runner")
    out.string.include?("Environment:")
    out.string.lines.last == "#{Dev::Cli::Runner::PROJECTLESS_EPILOGUE}\n"
  end

  test "dev help <path> outside a project renders a global group's usage" do
    Given "a Runner with no dev.yml, over its real service graph"
    out = StringIO.new
    runner = Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: out, host_os: HOST_OS)

    When "asking for help on plan"
    runner.run(["help", "plan"])

    Then
    out.string.include?("Usage: dev plan <command> [args...]")
    out.string.include?("  pull")
  end

  test "dev help learnings says where capture lives, which the root listing leaves out" do
    Given "a Runner with no dev.yml, over its real service graph"
    help_out = StringIO.new
    root_out = StringIO.new

    When "asking for the learnings group's usage and the root listing"
    Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: help_out, host_os: HOST_OS).run(["help", "learnings"])
    Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: root_out, host_os: HOST_OS).run([])

    Then "the group's usage carries the capture pointer; the root keeps the one-line summary"
    help_out.string.include?("Capture is agent-driven, not a dev verb: the capture-learning skill")
    help_out.string.include?("ai-flow's /learn on GitHub")
    !root_out.string.include?("Capture is agent-driven")
  end

  # --- the positional vocabulary (dev#630) ----------------------------------

  test "no builtin or group describes itself with a synopsis: every summary the listings render is one sentence, free of placeholders and alternatives" do
    Given "a Runner over a project with every gated builtin present — an image pin, targets, a release, a channel — walked through help and complete"
    out = StringIO.new
    runner = build_runner(
      out: out, root: pinned_root("myapp-linux"),
      targets: { "site" => { "desc" => "The site", "configs" => ["dev", "release"], "builder" => "true" } },
      commands: {
        "release" => { "targets" => ["site-release"] },
        "deploy" => { "commands" => { "staging" => { "desc" => "rsync to the box", "targets" => ["site-release"], "run" => "./bin/stage", "environment" => "host" } } },
      },
    )

    When "rendering the usage of every node in the tree"
    usages = every_path(runner, out).to_h { |path| [path, usage(runner, out, path)] }

    Then "the tree is the full one, and no node's summary line — what its parent lists — carries a `<` or a `|`"
    (%w[up deps cache container down build run package release deploy runner cd clone config cred engine learnings skills plan version help] -
      usages.keys.select { |path| path.size == 1 }.map(&:first)).empty?
    usages.keys.include?(["deps", "update"])
    usages.keys.include?(["deploy", "staging"])
    usages.keys.include?(["runner", "unregister"])
    usages.reject { |path, _usage| path.empty? }.map { |_path, usage| summary_of(usage) }.none? { |summary| summary.match?(/[<|]/) }
  end

  test "the root listing's second column is each builtin's one-sentence summary; `dev help <builtin>` spells its positionals" do
    Given
    out = StringIO.new
    runner = build_runner(out: out)

    When
    root = usage(runner, out, [])
    update = usage(runner, out, ["deps", "update"])

    Then
    root.include?("  deps …       Manage dependencies\n")
    update.start_with?(
      "Usage: dev deps update [<declaration>…]\n\n" \
        "Resolve dependency constraints and write lockfiles: every pin moves, or only the named declarations and what they need\n",
    )
    update.include?("Arguments:\n  <declaration>  a dependencies.rb declaration to move to the newest version it admits")
    !update.include?("Flags:")
  end

  test "an unknown child of a pure project group is reported with its full path" do
    Given "a dev.yml with a nested test group"
    runner = build_runner(
      commands: { "test" => { "commands" => { "unit" => { "run" => "rspec" } } } },
    )
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running an unknown child"
    runner.run(["test", "bogus"])

    Then "the error names the path as typed"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("Command 'test bogus' not found")

    Cleanup
    $stderr = old_stderr
  end

  test "run assembles the execution context and hands the command to the service" do
    Given "a Runner over an expecting command service, with a declared toolchain"
    root = Pathname.new(Dir.mktmpdir("runner-context-"))
    File.write(root / "dependencies.rb", <<~RUBY)
      require "dev/deps"
      Dev::Deps.define do
        ruby "9.9.9", tap: "d3mlabs/d3mlabs"
        python "3.12"
      end
    RUBY
    command_service = typed_mock(Dev::Cli::CommandService)
    ui = fake_ui
    runner = build_runner(commands: {}, command_service: command_service, ui: ui, root: root)

    When "we run a command with args"
    runner.run(["test", "--fast"])

    Then "the service got the argv and a fully-assembled context"
    1 * command_service.execute(
      ["test", "--fast"],
      context: all_of(responds_with(:ui, ui), responds_with(:project!, responds_with(:root, root))),
    ) >> true

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the project context carries the dev.yml runner roles, so register can resolve --role" do
    Given "a Runner over a dev.yml declaring a farm role"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(runner_roles: { "ue-farm" => { "labels" => %w[ue gpu] } }, command_service: command_service)

    When
    runner.run(["test"])

    Then
    1 * command_service.execute(
      ["test"],
      context: responds_with(:project!, responds_with(:runner_roles, { "ue-farm" => Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu]) })),
    ) >> true
  end

  test "run without a dev.yml assembles a projectless context" do
    Given "a Runner constructed with no dev.yml anywhere"
    command_service = typed_mock(Dev::Cli::CommandService)
    ui = fake_ui
    runner = Dev::Cli::Runner.new(dev_yaml_path: nil, ui: ui, command_service: command_service, host_os: HOST_OS)

    When "running up"
    runner.run(["up"])

    Then "the service got a context with a ui and no project half"
    1 * command_service.execute(["up"], context: all_of(responds_with(:ui, ui), responds_with(:project, nil))) >> true
  end

  test "a project command without a dev.yml maps to the no-dev.yml refusal" do
    Given "a Runner with no dev.yml, over its real service graph"
    runner = Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: StringIO.new, host_os: HOST_OS)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running a project command"
    runner.run(["test"])

    Then "the refusal names the missing dev.yml"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("no dev.yml found in this directory or any parent")
    $stderr.string.include?("Run dev from inside a project that defines a dev.yml.")

    Cleanup
    $stderr = old_stderr
  end

  test "project builtins are not registered without a dev.yml" do
    Given "a Runner with no dev.yml, over its real service graph"
    runner = Dev::Cli::Runner.new(dev_yaml_path: nil, ui: fake_ui, out: StringIO.new, host_os: HOST_OS)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running a project-scoped builtin"
    runner.run(%w[deps install])

    Then "the lookup fails like any other command outside a project"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("no dev.yml found in this directory or any parent")

    Cleanup
    $stderr = old_stderr
  end

  test "dev up in a project converges the host through the Runner's host service, so a test hands it a fake and the machine is untouched (dev#827)" do
    Given "a project with an empty lock and a Runner over a recording host service"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    ENV["DEV_DATA_ROOT"] = (root / "data").to_s
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([]))
    host_service = typed_mock(Dev::HostService)
    runner = build_runner(root: root, host_service: host_service)

    When "running up"
    runner.run(["up"])

    Then "the host half ran on the fake — the tooling converge, the RC hook, the skills — and the project's hygiene hooks after the install"
    1 * host_service.converge_tooling >> Dev::HostService::TOOLING_CONVERGED
    1 * host_service.install_rc_hook
    1 * host_service.sync_skills(project_root: nil)
    1 * host_service.sync_skills(project_root: root)
    1 * host_service.sync_learnings(project_root: root)
  end

  test "dev up --except project over a project up: override still narrows the install: the builtin stage reads its flags from the forwarded words (dev#826)" do
    Given "a lock with the ruby in project and shellcheck in shell, a project up: on the slot, and a Ui watching the install's frames"
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    ENV["DEV_DATA_ROOT"] = (root / "data").to_s
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([
      Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :project, version: "4.0.6", hash: nil, metadata: {}),
      Dev::Deps::Dependency.new(name: "shellcheck", integration: :brew, group: :shell, version: "0.10.0", hash: nil, metadata: {}),
    ]))
    ui = typed_mock(Dev::Ui)
    host_service = typed_mock(Dev::HostService)
    runner = build_runner(root: root, ui: ui, host_service: host_service, commands: { "up" => { "run" => "true", "desc" => "Setup" } })
    # The project tail runs for real, and CommandRunner#run chdirs the
    # process into the project root, which teardown deletes: restore it.
    original_cwd = Dir.pwd

    When "running up --except project; the project's up: script runs on the process's streams, captured here"
    capture_subprocess_io { runner.run(["up", "--except", "project"]) }

    Then "the install framed the shell group's pin alone (the frame is not entered: the mock yields nothing), then the project tail ran with the words"
    1 * ui.frame("brew: 1 pin")
    0 * ui.frame("ruby+brew: 2 pins")
    1 * ui.print_header("true --except project")
    _ * host_service.converge_tooling >> Dev::HostService::TOOLING_CONVERGED
    _ * host_service.install_rc_hook
    _ * host_service.sync_skills
    _ * host_service.sync_learnings

    Cleanup
    Dir.chdir(original_cwd)
  end

  test "a dev.yml with the removed ruby: key maps to a clean error inside run" do
    Given "a Runner over a dev.yml that still carries ruby:"
    tmp = Tempfile.new(["dev", ".yml"])
    tmp.write(YAML.dump({ "name" => "testproject", "ruby" => "3.3.0", "commands" => {} }))
    tmp.flush
    runner = Dev::Cli::Runner.new(dev_yaml_path: Pathname.new(tmp.path), ui: fake_ui, out: StringIO.new, host_os: HOST_OS)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "running any command"
    runner.run(["test"])

    Then "the migration message reaches stderr as a dev: error"
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev.yml `ruby:` is no longer supported")

    Cleanup
    $stderr = old_stderr
    tmp.close!
  end

  test "a failed waited child exits with the child's status" do
    Given "a Runner whose service raises the child's failure"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)

    When "we run the command"
    runner.run(["up"])

    Then "the child's status is the exit status"
    _ * command_service.execute >> raises(Dev::Cli::CommandRunner::CommandFailedError.new(exit_status: 7))
    e = raises SystemExit
    e.status == 7
  end

  test "a signal-killed child exits 128 plus the signal number" do
    Given "a Runner whose service raises the child's signal death"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run the command"
    runner.run(["up"])

    Then "the signal is reported under the dev: prefix"
    _ * command_service.execute >> raises(Dev::Cli::CommandRunner::CommandKilledError.new(signal: 15))
    e = raises SystemExit
    e.status == 143
    $stderr.string.include?("dev: command killed by signal 15")

    Cleanup
    $stderr = old_stderr
  end

  test "a child that never spawned exits 127" do
    Given "a Runner whose service raises the spawn failure"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run the command"
    runner.run(["up"])

    Then "the spawn failure is reported under the dev: prefix"
    _ * command_service.execute >> raises(Dev::Cli::CommandRunner::CommandSpawnError.new)
    e = raises SystemExit
    e.status == 127
    $stderr.string.include?("dev: command could not be spawned")

    Cleanup
    $stderr = old_stderr
  end

  test "an ArgumentError is reported as a clean dev error with exit 1" do
    Given "a Runner whose service raises a usage error"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run the command"
    runner.run(["cache"])

    Then "the message reaches stderr under the dev: prefix"
    _ * command_service.execute >> raises(ArgumentError.new("usage: dev cache gc [--ttl <span>]"))
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev: usage: dev cache gc [--ttl <span>]")

    Cleanup
    $stderr = old_stderr
  end

  test "a dependencies.rb the DSL refuses is the author's error: its message under the dev: prefix, exit 1, no backtrace (dev#886)" do
    Given "a Runner whose service trips a DSL refusal while loading the manifest"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run the command"
    runner.run(["deps", "update"])

    Then "the refusal is reported as a dev error with exit 1"
    _ * command_service.execute >> raises(
      Dev::Deps::GroupDSL::TargetNotOfDependencyError.new('targets: entry "gtest" is not a target of "googletest"'),
    )
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?('dev: targets: entry "gtest" is not a target of "googletest"')

    Cleanup
    $stderr = old_stderr
  end

  test "GitHub refusing a runner query is a clean dev error with exit 1, not a backtrace (dev#493)" do
    Given "a Runner whose service surfaces the registry's refusal"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run the command"
    runner.run(["runner", "register"])

    Then "GitHub's words reach stderr under the dev: prefix"
    _ * command_service.execute >> raises(Dev::RunnerRegistry::QueryError.new("gh api orgs/d3mlabs/actions/runner-groups failed (HTTP 403)"))
    e = raises SystemExit
    e.status == 1
    $stderr.string.include?("dev: gh api orgs/d3mlabs/actions/runner-groups failed (HTTP 403)")

    Cleanup
    $stderr = old_stderr
  end

  test "an install with failures is the operator's error: its causes under the dev: prefix, exit 1, no backtrace (dev#833)" do
    Given "a Runner whose service surfaces the installer's failures"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)
    old_stderr = $stderr
    $stderr = StringIO.new

    When "we run the command"
    runner.run(["up"])

    Then "the summary and each cause reach stderr"
    _ * command_service.execute >> raises(Dev::Deps::Installer::InstallFailedError.new(["ficsit: SML@3.12.1 has no resolved platforms"]))
    e = raises SystemExit
    e.status == 1
    $stderr.string.start_with?("dev: 1 dependency install failure(s) — installs are idempotent, fix the causes and rerun:\n")
    $stderr.string.include?("  ficsit: SML@3.12.1 has no resolved platforms")

    Cleanup
    $stderr = old_stderr
  end

  test "an unmapped error is a dev bug and re-raises with its backtrace" do
    Given "a Runner whose service raises an unmapped error class"
    command_service = typed_mock(Dev::Cli::CommandService)
    runner = build_runner(commands: {}, command_service: command_service)

    When "we run the command"
    runner.run(["deps"])

    Then
    _ * command_service.execute >> raises(Dev::Deps::ArtifactStore::PublishOutsideStagingError.new("elsewhere"))
    raises Dev::Deps::ArtifactStore::PublishOutsideStagingError
  end

  private

  # One command's output: run it on a Runner built over +out+, read, then
  # clear the stream for the next run.
  def capture(runner, out, argv)
    runner.run(argv)
    captured = out.string.dup
    out.truncate(0)
    out.rewind
    captured
  end

  # `dev help <path>`.
  def usage(runner, out, path)
    capture(runner, out, ["help", *path])
  end

  # The desc's first line as printed: what follows the usage block.
  def summary_of(usage)
    usage.lines.map(&:chomp).drop_while { |line| line.start_with?("Usage:", "       dev ") }.drop_while(&:empty?).fetch(0)
  end

  # Every visible path in the tree, the root included, found the way a
  # shell does: `complete` names a node's children, and a node has
  # children exactly when its usage prints the subcommand form.
  def every_path(runner, out, path = [])
    return [path] unless usage(runner, out, path).include?("#{["dev", *path].join(" ")} <command> [args...]")

    children = capture(runner, out, ["complete", *path]).lines.map(&:chomp)
    [path] + children.flat_map { |child| every_path(runner, out, [*path, child]) }
  end

  # A Runner over a dev.yml written into the project root — a temp dir of
  # the helper's own unless the test passes one — since the root is the
  # dev.yml's directory.
  # The host service defaults to a strict mock: a path that reaches the
  # host half (`up`'s converge, the RC hook, the skills) fails the test
  # naming the call, rather than converging this machine.
  def build_runner(name: "testproject", commands: {}, targets: nil, runner: nil, runner_roles: nil, command_service: nil,
    ui: fake_ui, out: StringIO.new, root: nil, gh: FakeGh.new, host_service: typed_mock(Dev::HostService))
    root ||= (@tmp_roots ||= []).push(Pathname.new(Dir.mktmpdir("runner-test-"))).fetch(-1)

    yaml = { "name" => name, "commands" => commands }
    yaml["targets"] = targets if targets
    yaml["runner"] = runner if runner
    yaml["runner_roles"] = runner_roles if runner_roles
    (root / "dev.yml").write(YAML.dump(yaml))

    # The deployment ledger and the release archive are the forge: scripted, never reached.
    Dev::Cli::Runner.new(
      dev_yaml_path: root / "dev.yml", ui: ui, out: out, command_service: command_service, host_os: HOST_OS, host_service: host_service,
      deployments_factory: ->(_root) { Dev::Lifecycle::GithubDeployments.new(gh:) },
      releases_factory: ->(_root) { Dev::Lifecycle::GithubReleases.new(gh:) },
    )
  end

  # Make the root a checkout with everything in it — the dev.yml included —
  # committed: a package verb reads the tree's git state, and ships only
  # what a clean tree produced. The checkout ignores what dev materializes
  # into it (Footprint, as `dev up` leaves every adopting repo): a verb's
  # install trusts the project's shadowenv, which writes under
  # `.shadowenv.d/`, and that must not dirty the tree.
  def commit_tree(root)
    Dev::Footprint::Gitignore.new.apply(root)
    Open3.capture2e("git", "-C", root.to_s, "init", "-q")
    Open3.capture2e("git", "-C", root.to_s, "add", ".")
    Open3.capture2e("git", "-C", root.to_s, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one")
  end

  # A checkout whose lock pins these images (dev#277), removed in teardown.
  def pinned_root(*names)
    root = Pathname.new(Dir.mktmpdir("runner-test-"))
    (@tmp_roots ||= []).push(root)
    pins = names.map do |name|
      Dev::Deps::Dependency.new(
        name: name, integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
        metadata: {
          "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
          "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
        },
      )
    end
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new(pins)))
    root
  end

  def teardown
    %w[DEV_DATA_ROOT CI].each { |name| @original_env.key?(name) ? ENV[name] = @original_env[name] : ENV.delete(name) }
    @tmp_roots&.each { |root| FileUtils.rm_rf(root) }
    super
  end

  def fake_ui
    typed_mock(Dev::Ui)
  end
end

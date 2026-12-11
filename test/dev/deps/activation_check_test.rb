# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/exit_statuses"
require "dev/deps/activation_check"
require "dev/deps/dependency"
require "dev/deps/toolchain_exec"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ActivationCheckTest < Minitest::Test
  include ExitStatuses

  # Answers each probe from a table keyed on the interpreter it is about:
  # what `command -v` finds and what the version probe prints. An
  # interpreter with no row is absent from the activated PATH.
  class ScriptedExec
    include Dev::Deps::ToolchainExec
    include ExitStatuses

    attr_reader :calls

    def initialize(found)
      @found = found
      @calls = []
    end

    def capture3(*command, env: {})
      @calls << command
      interpreter = command.first == "sh" ? command.last.split.last : command.first
      path, version = @found[interpreter]
      return ["", "#{interpreter}: not found", exit_status(127)] unless path

      [command.first == "sh" ? "#{path}\n" : version, "", exit_status(0)]
    end
  end

  test "every interpreter pin is probed through the project activation and a pin the probe agrees with passes; other pins are not interpreters" do
    Given
    exec = ScriptedExec.new("ruby" => ["/opt/homebrew/Cellar/ruby@4.0.6/4.0.6/bin/ruby", "4.0.6"],
      "python3" => ["/tmp/p/.venv/bin/python3", "3.12.8"])
    check = Dev::Deps::ActivationCheck.new(exec:, shadowenv_dir: Pathname("/nonexistent"))

    When
    check.check!([ruby_pin("4.0.6"), python_pin("3.12.8"), brew_pin("cmake")])

    Then
    exec.calls == [
      ["sh", "-c", "command -v ruby"], ["ruby", "-e", "print RUBY_VERSION"],
      ["sh", "-c", "command -v python3"], ["python3", "-c", "import platform; print(platform.python_version(), end='')"],
    ]
  end

  test "a formula revision suffix on the lock's version is brew's, not the interpreter's: 3.12.8_1 is 3.12.8 on the PATH" do
    Given
    exec = ScriptedExec.new("python3" => ["/tmp/p/.venv/bin/python3", "3.12.8"])
    check = Dev::Deps::ActivationCheck.new(exec:, shadowenv_dir: Pathname("/nonexistent"))

    When
    check.check!([python_pin("3.12.8_1")])

    Then
    exec.calls.size == 2
  end

  test "an interpreter the activated PATH resolves at another version is refused naming the pin, what was found and where, and the lisp whose prepend put it first (dev#948)" do
    Given "a .shadowenv.d whose brew lisp, written after the ruby's, prepends the dir the wrong ruby is in"
    root = Pathname(Dir.mktmpdir("activation-check-"))
    dir = root / ".shadowenv.d"
    dir.mkpath
    (dir / "510_ruby.lisp").write(%((provide "ruby" "4.0.6")\n(env/prepend-to-pathlist "PATH" "/opt/homebrew/Cellar/ruby@4.0.6/4.0.6/bin")\n))
    (dir / "515_brew.lisp").write(%((provide "brew" "x")\n(env/prepend-to-pathlist "PATH" "/opt/homebrew/opt/ruby/bin")\n(env/prepend-to-pathlist "PATH" "/opt/homebrew/opt/gh/bin")\n))
    exec = ScriptedExec.new("ruby" => ["/opt/homebrew/opt/ruby/bin/ruby", "4.0.10"])
    check = Dev::Deps::ActivationCheck.new(exec:, shadowenv_dir: dir)

    When
    check.check!([ruby_pin("4.0.6")])

    Then
    error = raises(Dev::Deps::ActivationCheck::InterpreterMismatchError)
    error.message.include?("ruby 4.0.6")
    error.message.include?("4.0.10")
    error.message.include?("/opt/homebrew/opt/ruby/bin/ruby")
    error.message.include?("515_brew.lisp")
    !error.message.include?("510_ruby.lisp")

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a wrong interpreter no lisp put there came from the shell's own PATH: the message says so instead of naming a file" do
    Given
    root = Pathname(Dir.mktmpdir("activation-check-"))
    dir = root / ".shadowenv.d"
    dir.mkpath
    (dir / "510_ruby.lisp").write(%((provide "ruby" "4.0.6")\n(env/prepend-to-pathlist "PATH" "/opt/homebrew/Cellar/ruby@4.0.6/4.0.6/bin")\n))
    exec = ScriptedExec.new("ruby" => ["/usr/bin/ruby", "2.6.10"])
    check = Dev::Deps::ActivationCheck.new(exec:, shadowenv_dir: dir)

    When
    check.check!([ruby_pin("4.0.6")])

    Then
    error = raises(Dev::Deps::ActivationCheck::InterpreterMismatchError)
    error.message.include?("/usr/bin/ruby")
    error.message.include?("no file in #{dir} prepends /usr/bin")

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "an interpreter the activated PATH does not resolve at all is the same refusal: the pin, and that nothing answered" do
    Given
    exec = ScriptedExec.new({})
    check = Dev::Deps::ActivationCheck.new(exec:, shadowenv_dir: Pathname("/nonexistent"))

    When
    check.check!([python_pin("3.12.8")])

    Then
    error = raises(Dev::Deps::ActivationCheck::InterpreterMismatchError)
    error.message.include?("python 3.12.8")
    error.message.include?("no `python3` on the activated PATH")
  end

  test "InterpreterMismatchError is a RuntimeError: the CLI boundary prints it as a `dev:` line and exits 1" do
    Expect
    Dev::Deps::ActivationCheck::InterpreterMismatchError.superclass == RuntimeError
  end

  private

  def ruby_pin(version)
    Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :project, version:, hash: nil, metadata: {})
  end

  def python_pin(version)
    Dev::Deps::Dependency.new(name: "python", integration: :python, group: :project, version:, hash: nil, metadata: {})
  end

  def brew_pin(name)
    Dev::Deps::Dependency.new(name:, integration: :brew, group: :build, version: "1.0.0", hash: nil, metadata: {})
  end
end

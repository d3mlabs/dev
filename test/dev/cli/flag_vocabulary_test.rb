# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/flag_vocabulary"
require "dev/cli/command"

# A builtin declaring a vocabulary, or opaque, for the gate to read.
class VocabularyFakeBuiltin < Dev::Cli::BuiltinCommand
  def initialize(flags: [], retired_flags: {}, opaque_args: false)
    super()
    @flags = flags
    @retired_flags = retired_flags
    @opaque_args = opaque_args
  end

  attr_reader :flags, :retired_flags

  def desc
    "a builtin"
  end

  def category
    Dev::Cli::Command::Category::Workflow
  end

  def opaque_args?
    @opaque_args
  end

  def call(args:, context:); end
end unless defined?(VocabularyFakeBuiltin)

transform!(RSpock::AST::Transformation)
class Dev::Cli::FlagVocabularyTest < Minitest::Test
  test "#{token.inspect} #{expected ? "is" : "is not"} flag-shaped" do
    Given "the vocabulary"
    vocabulary = Dev::Cli::FlagVocabulary.new

    Expect
    vocabulary.flag?(token) == expected

    Where
    token      | expected
    "-h"       | true
    "--help"   | true
    "--keep=3" | true
    "---x"     | true
    "-"        | false
    "--"       | false
    "word"     | false
    ""         | false
  end

  test "help_requested? sees a help flag anywhere before the terminator: #{args.inspect} → #{expected}" do
    Given "the vocabulary"
    vocabulary = Dev::Cli::FlagVocabulary.new

    Expect
    vocabulary.help_requested?(args) == expected

    Where
    args                              | expected
    ["--help"]                        | true
    ["-h"]                            | true
    ["Carve system", "--org", "-h"]   | true
    ["--help", "--", "x"]             | true
    []                                | false
    ["help"]                          | false
    ["--org"]                         | false
    ["--", "--help"]                  | false
  end

  test "parse reads a declared switch, a value flag in either form, a repeatable one, and the positionals" do
    Given "a builtin declaring --keep (value), --group (value) and --tool-caches (switch)"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(flags: [
      Dev::Cli::Flag.new("--keep", takes_value: true),
      Dev::Cli::Flag.new("--group", takes_value: true),
      Dev::Cli::Flag.new("--tool-caches"),
    ])

    When "parsing a mix, with the terminator guarding a flag-shaped positional"
    args = vocabulary.parse(
      command, path: ["cache", "gc"],
      args: ["--tool-caches", "--keep", "3", "--group=a", "x", "--group", "b", "--", "--bogus", "--"],
    )

    Then "every axis is read, the words after the terminator are kept apart as the trailing words, and the words are kept as typed"
    args.flag?("--tool-caches")
    args.value("--keep") == "3"
    args.values("--group") == ["a", "b"]
    args.positionals == ["x", "--bogus", "--"]
    args.trailing == ["--bogus", "--"]
    args.words == ["--tool-caches", "--keep", "3", "--group=a", "x", "--group", "b", "--", "--bogus", "--"]
  end

  test "without a terminator nothing trails: #{args.inspect}" do
    Expect
    Dev::Cli::FlagVocabulary.new.parse(VocabularyFakeBuiltin.new, path: ["run"], args: args).trailing == []

    Where
    args
    []
    ["x"]
    ["x", "--help"]
  end

  test "a value flag consumes the next token whatever its shape: #{args.inspect}" do
    Given "a builtin declaring --labels (value)"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(flags: [Dev::Cli::Flag.new("--labels", takes_value: true)])

    Expect "the value is the value, not an unknown flag"
    vocabulary.parse(command, path: ["runner", "register"], args: args).value("--labels") == expected

    Where
    args                 | expected
    ["--labels", "-x"]   | "-x"
    ["--labels", "--"]   | "--"
    ["--labels", "-"]    | "-"
    ["--labels=-x"]      | "-x"
    ["--labels", "a,b"]  | "a,b"
  end

  test "parse with nothing to parse is empty" do
    Expect
    Dev::Cli::FlagVocabulary.new.parse(VocabularyFakeBuiltin.new, path: ["plain"], args: []) == Dev::Cli::ParsedArgs.new
  end

  test "parse accepts the help flags at every node as switches: they are in every vocabulary" do
    Given "a builtin declaring nothing and a group"
    vocabulary = Dev::Cli::FlagVocabulary.new
    group = Dev::Cli::CommandGroup.new(
      path: ["deps"], desc: "deps", category: Dev::Cli::Command::Category::Environment,
      children: { "path" => VocabularyFakeBuiltin.new },
    )

    Expect
    vocabulary.parse(VocabularyFakeBuiltin.new, path: ["plain"], args: ["--help"]).flag?("--help")
    vocabulary.parse(group, path: ["deps"], args: ["-h"]).flag?("-h")
  end

  test "parse refuses a flag outside the vocabulary, naming it and the node" do
    Given "a builtin declaring --blank and --org, at plan new"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(flags: [Dev::Cli::Flag.new("--blank"), Dev::Cli::Flag.new("--org")])

    When "parsing a typo'd flag after a positional"
    error = assert_raises(Dev::Cli::FlagVocabulary::UnknownFlagError) do
      vocabulary.parse(command, path: ["plan", "new"], args: ["Carve system", "--hlep"])
    end

    Then "the error carries the token as typed, the path and the node, and reads as a usage error"
    error.is_a?(Dev::Cli::FlagVocabulary::UsageError)
    error.flag == "--hlep"
    error.path == ["plan", "new"]
    error.command == command
    error.message == "unknown flag '--hlep' for 'dev plan new'"
  end

  test "parse refuses a retired flag as unknown, the message naming what replaced it: #{args.inspect} (dev#1163)" do
    Given "a builtin declaring --reach and retiring --subtree and --yes"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(
      flags: [Dev::Cli::Flag.new("--reach")],
      retired_flags: { "--subtree" => "a bare `build` builds the subtree; --reach follows blockers", "--yes" => "nothing is asked" },
    )

    When
    error = assert_raises(Dev::Cli::FlagVocabulary::RetiredFlagError) { vocabulary.parse(command, path: ["plan", "build"], args: args) }

    Then "an unknown flag, as typed, with the replacement; the live flag still parses"
    error.is_a?(Dev::Cli::FlagVocabulary::UnknownFlagError)
    error.flag == flag
    error.message == message
    vocabulary.parse(command, path: ["plan", "build"], args: ["104", "--reach"]).flag?("--reach")

    Where
    args                       | flag           | message
    ["104", "--subtree"]       | "--subtree"    | "unknown flag '--subtree' (retired: a bare `build` builds the subtree; --reach follows blockers) for 'dev plan build'"
    ["--yes", "104"]           | "--yes"        | "unknown flag '--yes' (retired: nothing is asked) for 'dev plan build'"
    ["104", "--subtree=true"]  | "--subtree=true" | "unknown flag '--subtree=true' (retired: a bare `build` builds the subtree; --reach follows blockers) for 'dev plan build'"
  end

  test "a retired flag after the terminator is a positional, and one in an opaque node's words is the script's" do
    Given
    vocabulary = Dev::Cli::FlagVocabulary.new
    retired = { "--subtree" => "gone" }
    command = VocabularyFakeBuiltin.new(retired_flags: retired)
    opaque = VocabularyFakeBuiltin.new(retired_flags: retired, opaque_args: true)

    Expect
    vocabulary.parse(command, path: ["plan", "build"], args: ["--", "--subtree"]).positionals == ["--subtree"]
    vocabulary.parse(opaque, path: ["complete"], args: ["--subtree"]).words == ["--subtree"]
  end

  test "parse refuses an undeclared value-flag by its name" do
    Given "a builtin declaring --keep"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(flags: [Dev::Cli::Flag.new("--keep", takes_value: true)])

    When "parsing an undeclared flag in the inline form"
    vocabulary.parse(command, path: ["cache", "gc"], args: ["--kep=3"])

    Then
    raises Dev::Cli::FlagVocabulary::UnknownFlagError
  end

  test "parse refuses a value flag with nothing after it" do
    Given "a builtin declaring --keep (value)"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(flags: [Dev::Cli::Flag.new("--keep", takes_value: true)])

    When "parsing the flag as the last token"
    error = assert_raises(Dev::Cli::FlagVocabulary::MissingFlagValueError) do
      vocabulary.parse(command, path: ["cache", "gc"], args: ["--keep"])
    end

    Then
    error.is_a?(Dev::Cli::FlagVocabulary::UsageError)
    error.message == "flag '--keep' needs a value for 'dev cache gc'"
  end

  test "parse refuses a value on a switch" do
    Given "a builtin declaring --org (switch)"
    vocabulary = Dev::Cli::FlagVocabulary.new
    command = VocabularyFakeBuiltin.new(flags: [Dev::Cli::Flag.new("--org")])

    When "parsing it with an inline value"
    error = assert_raises(Dev::Cli::FlagVocabulary::UnexpectedFlagValueError) do
      vocabulary.parse(command, path: ["plan", "new"], args: ["--org=yes"])
    end

    Then
    error.is_a?(Dev::Cli::FlagVocabulary::UsageError)
    error.message == "flag '--org' takes no value for 'dev plan new'"
  end

  test "parse refuses at the root too: the message names bare dev" do
    Given "a root group"
    vocabulary = Dev::Cli::FlagVocabulary.new
    root = Dev::Cli::CommandGroup.root(desc: "commands", children: { "up" => VocabularyFakeBuiltin.new })

    When "parsing a flag the root does not know"
    error = assert_raises(Dev::Cli::FlagVocabulary::UnknownFlagError) { vocabulary.parse(root, path: [], args: ["--bogus"]) }

    Then
    error.message == "unknown flag '--bogus' for 'dev'"
  end

  test "parse forwards an opaque node's words verbatim: foreign flags, help flags, terminator and all" do
    Given "a project command and an opaque builtin"
    vocabulary = Dev::Cli::FlagVocabulary.new
    project = Dev::Cli::ProjectCommand.new(run: "./bin/test.sh")
    opaque = VocabularyFakeBuiltin.new(opaque_args: true)
    words = ["--fast", "--help", "--", "-h"]

    Expect "the words, as the positionals too — nothing is interpreted"
    vocabulary.parse(project, path: ["test"], args: words) == Dev::Cli::ParsedArgs.new(words: words, positionals: words)
    vocabulary.parse(opaque, path: ["complete"], args: words) == Dev::Cli::ParsedArgs.new(words: words, positionals: words)
  end

  test "parse treats the override of a builtin as the project's: opaque" do
    Given "a project run on a builtin's slot, the builtin declaring nothing"
    vocabulary = Dev::Cli::FlagVocabulary.new
    overridden = Dev::Cli::OverriddenCommand.new(
      builtin: VocabularyFakeBuiltin.new, project: Dev::Cli::ProjectCommand.new(run: "./bin/up.sh"),
    )

    Expect
    vocabulary.parse(overridden, path: ["up"], args: ["--anything"]).words == ["--anything"]
  end

  test "parse reads an overridden builtin's own flags out of the words it forwards: #{words.inspect} (dev#826)" do
    Given "a project run on the slot of a builtin declaring a value flag and a switch"
    vocabulary = Dev::Cli::FlagVocabulary.new
    builtin = VocabularyFakeBuiltin.new(flags: [
      Dev::Cli::Flag.new("--target", takes_value: true), Dev::Cli::Flag.new("--no-cache"),
    ])
    overridden = Dev::Cli::OverriddenCommand.new(builtin:, project: Dev::Cli::ProjectCommand.new(run: "./bin/up.sh"))

    When
    parsed = vocabulary.parse(overridden, path: ["up"], args: words)

    Then "the words and positionals are verbatim — the script's — and the builtin stage reads its flags; foreign flags, help and anything after -- are not its"
    parsed.words == words
    parsed.positionals == words
    parsed.values("--target") == targets
    parsed.flag?("--no-cache") == no_cache
    parsed.trailing == []

    Where
    words                                               | targets             | no_cache
    ["--target", "tests"]                               | ["tests"]           | false
    ["--target=tests", "--target", "format", "--fast"]  | ["tests", "format"] | false
    ["--no-cache", "--help", "-x"]                      | []                  | true
    ["--fast", "--", "--target", "tests", "--no-cache"] | []                  | false
    []                                                  | []                  | false
  end

  test "parse refuses an overridden builtin's value flag with nothing after it: the builtin named it, so the value is owed" do
    Given "the slot and `--target` as the last word"
    vocabulary = Dev::Cli::FlagVocabulary.new
    builtin = VocabularyFakeBuiltin.new(flags: [Dev::Cli::Flag.new("--target", takes_value: true)])
    overridden = Dev::Cli::OverriddenCommand.new(builtin:, project: Dev::Cli::ProjectCommand.new(run: "./bin/up.sh"))

    When
    vocabulary.parse(overridden, path: ["up"], args: ["--target"])

    Then
    error = raises Dev::Cli::FlagVocabulary::MissingFlagValueError
    error.message == "flag '--target' needs a value for 'dev up'"
  end
end

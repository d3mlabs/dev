# typed: strict
# frozen_string_literal: true

require_relative "command"
require_relative "flag"
require_relative "parsed_args"

module Dev
  module Cli
    # The one rule for `-`-prefixed arguments at a dev-defined node,
    # the cobra/gh convention: `-h` / `--help` anywhere among a node's
    # arguments asks for that node's usage; any other flag not in the node's
    # declared vocabulary (Command#flags) is a usage error, as is a value
    # flag with no value or a switch given one; a literal `--` ends option
    # parsing, so everything after it is positional data — neither help nor
    # a violation. A value flag consumes the next token whatever its shape
    # (`--labels -x`). Opaque nodes (Command#opaque_args?: a project `run:`,
    # `complete`) are exempt: their argv is someone else's and is forwarded
    # untouched.
    #
    # Stateless. Parsing happens before a command sees its args, so a
    # builtin reads only the flags it declared (ParsedArgs): nothing else
    # reaches it.
    class FlagVocabulary
      extend T::Sig

      # Every dev-defined node answers to these.
      HELP_FLAGS = T.let(["-h", "--help"].freeze, T::Array[String])
      # getopt's end-of-options marker.
      TERMINATOR = "--"

      # A malformed command line at a node. Carries the node so the CLI
      # boundary can print its usage beside the message.
      class UsageError < StandardError
        extend T::Sig

        sig { returns(String) }
        attr_reader :flag

        sig { returns(T::Array[String]) }
        attr_reader :path

        sig { returns(Command) }
        attr_reader :command

        # @param flag [String] the flag at fault, as typed
        # @param path [Array<String>] the node's path from the root
        # @param command [Command] the node
        # @param message [String] what is wrong with the flag
        sig { params(flag: String, path: T::Array[String], command: Command, message: String).void }
        def initialize(flag:, path:, command:, message:)
          @flag = flag
          @path = path
          @command = command
          super("#{message} for '#{["dev", *path].join(" ")}'")
        end
      end

      # A `-`-prefixed argument outside the node's vocabulary.
      class UnknownFlagError < UsageError
        sig { params(flag: String, path: T::Array[String], command: Command, message: String).void }
        def initialize(flag:, path:, command:, message: "unknown flag '#{flag}'")
          super(flag:, path:, command:, message:)
        end
      end

      # An unknown flag the node once declared (Command#retired_flags):
      # refused as any unknown flag is, the message saying what replaced
      # it, so the operator who typed the old spelling reads the new one.
      class RetiredFlagError < UnknownFlagError
        sig { params(flag: String, path: T::Array[String], command: Command, replacement: String).void }
        def initialize(flag:, path:, command:, replacement:)
          super(flag:, path:, command:, message: "unknown flag '#{flag}' (retired: #{replacement})")
        end
      end

      # A value flag as the last token, with nothing to take.
      class MissingFlagValueError < UsageError
        sig { params(flag: String, path: T::Array[String], command: Command).void }
        def initialize(flag:, path:, command:)
          super(flag:, path:, command:, message: "flag '#{flag}' needs a value")
        end
      end

      # A switch given an inline value (`--org=yes`).
      class UnexpectedFlagValueError < UsageError
        sig { params(flag: String, path: T::Array[String], command: Command).void }
        def initialize(flag:, path:, command:)
          super(flag:, path:, command:, message: "flag '#{flag}' takes no value")
        end
      end

      # Whether a token is an option name: `-`-prefixed, but neither the lone
      # `-` (stdin, by convention) nor the `--` terminator.
      #
      # @param token [String]
      # @return [Boolean]
      sig { params(token: String).returns(T::Boolean) }
      def flag?(token)
        token.start_with?("-") && token.length > 1 && token != TERMINATOR
      end

      # Whether the args ask for help: a help flag anywhere before the
      # terminator. Callers decide what the node is first — an opaque node's
      # `--help` is data (Command#opaque_args?).
      #
      # @param args [Array<String>] a node's args (argv after its path)
      # @return [Boolean]
      sig { params(args: T::Array[String]).returns(T::Boolean) }
      def help_requested?(args)
        options(args).any? { |token| HELP_FLAGS.include?(token) }
      end

      # The node's args, parsed against its vocabulary: verbatim for an
      # opaque node (the words are the positionals too, and the flags the
      # node itself declares are read out of them — parse_opaque); otherwise
      # each flag read by its declared arity and the terminator consumed, so
      # a builtin sees `--help` after `--` as the positional it is.
      #
      # @param command [Command] the resolved node
      # @param path [Array<String>] the path that reached it
      # @param args [Array<String>] the tokens left over for it
      # @return [ParsedArgs]
      # @raise [RetiredFlagError] for a flag the node retired, naming its replacement
      # @raise [UnknownFlagError] for a flag outside the node's vocabulary
      # @raise [MissingFlagValueError] for a value flag with nothing after it
      # @raise [UnexpectedFlagValueError] for a switch given an inline value
      sig { params(command: Command, path: T::Array[String], args: T::Array[String]).returns(ParsedArgs) }
      def parse(command, path:, args:)
        return parse_opaque(command, path:, args:) if command.opaque_args?

        declared = command.flags.to_h { |flag| [flag.name, flag] }
        positionals = T.let([], T::Array[String])
        switches = T.let([], T::Array[String])
        values = T.let({}, T::Hash[String, T::Array[String]])
        trailing = T.let([], T::Array[String])
        tokens = args.dup
        while (token = tokens.shift)
          if token == TERMINATOR
            trailing = tokens
            positionals.concat(tokens)
            break
          end
          unless flag?(token)
            positionals << token
            next
          end

          name, inline_value = token.split("=", 2)
          name = T.must(name)
          if HELP_FLAGS.include?(name)
            switches << name
            next
          end

          flag = declared[name] || refuse_undeclared(name, token, command:, path:)
          read_flag(flag, inline_value, tokens, switches:, values:, path:, command:)
        end

        ParsedArgs.new(words: args, positionals:, switches:, values:, trailing:)
      end

      private

      # An opaque node's argv is someone else's — a project `run:`'s, the
      # argv `complete` describes — so the words are forwarded verbatim as
      # the positionals too, and nothing in them is a usage error: a flag
      # the node does not declare, `--help`, the terminator are the
      # process's to read. What the node does declare is read out of the
      # words before the terminator by its arity: an overridden builtin
      # (OverriddenCommand#flags is its builtin's) has a stage of its own
      # that reads `--target`, `--except`, `--no-cache` the way the plain
      # builtin would, while the project tail still receives every word.
      #
      # @param command [Command] the opaque node
      # @param path [Array<String>] the path that reached it
      # @param args [Array<String>] the tokens left over for it
      # @return [ParsedArgs]
      # @raise [MissingFlagValueError] for a declared value flag with nothing after it
      # @raise [UnexpectedFlagValueError] for a declared switch given an inline value
      sig { params(command: Command, path: T::Array[String], args: T::Array[String]).returns(ParsedArgs) }
      def parse_opaque(command, path:, args:)
        declared = command.flags.to_h { |flag| [flag.name, flag] }
        switches = T.let([], T::Array[String])
        values = T.let({}, T::Hash[String, T::Array[String]])
        tokens = options(args).dup
        while (token = tokens.shift)
          next unless flag?(token)

          name, inline_value = token.split("=", 2)
          flag = declared[T.must(name)]
          next if flag.nil?

          read_flag(flag, inline_value, tokens, switches:, values:, path:, command:)
        end

        ParsedArgs.new(words: args, positionals: args, switches:, values:)
      end

      # A flag the node does not declare: retired, with its replacement in
      # the message, or plainly unknown.
      #
      # @param name [String] the flag's name, without any inline value
      # @param token [String] the flag as typed
      # @param command [Command] for the error
      # @param path [Array<String>] for the error
      # @return [void] never returns
      # @raise [RetiredFlagError] when the node retired the flag
      # @raise [UnknownFlagError] otherwise
      sig { params(name: String, token: String, command: Command, path: T::Array[String]).returns(T.noreturn) }
      def refuse_undeclared(name, token, command:, path:)
        replacement = command.retired_flags[name]
        raise RetiredFlagError.new(flag: token, path:, command:, replacement:) if replacement

        raise UnknownFlagError.new(flag: token, path:, command:)
      end

      # One declared flag read by its arity: a value flag takes its inline
      # value or the next token, a switch takes none.
      #
      # @param flag [Flag] the declaration
      # @param inline_value [String, nil] what followed `=` in the token
      # @param tokens [Array<String>] the tokens after it; a value flag shifts one
      # @param switches [Array<String>] the switches seen so far, appended to
      # @param values [Hash{String => Array<String>}] the values seen so far, appended to
      # @param path [Array<String>] for the error
      # @param command [Command] for the error
      # @return [void]
      # @raise [MissingFlagValueError] for a value flag with nothing after it
      # @raise [UnexpectedFlagValueError] for a switch given an inline value
      sig do
        params(
          flag: Flag, inline_value: T.nilable(String), tokens: T::Array[String],
          switches: T::Array[String], values: T::Hash[String, T::Array[String]],
          path: T::Array[String], command: Command,
        ).void
      end
      def read_flag(flag, inline_value, tokens, switches:, values:, path:, command:)
        if flag.takes_value?
          value = inline_value || tokens.shift
          raise MissingFlagValueError.new(flag: flag.name, path:, command:) if value.nil?

          (values[flag.name] ||= []) << value
        else
          raise UnexpectedFlagValueError.new(flag: flag.name, path:, command:) unless inline_value.nil?

          switches << flag.name
        end
      end

      # The tokens option parsing applies to: everything before the first
      # terminator (all of them when there is none).
      #
      # @param args [Array<String>]
      # @return [Array<String>]
      sig { params(args: T::Array[String]).returns(T::Array[String]) }
      def options(args)
        index = args.index(TERMINATOR)
        index ? T.must(args[0...index]) : args
      end
    end
  end
end

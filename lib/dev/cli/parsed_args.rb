# typed: strict
# frozen_string_literal: true

require_relative "flag"
require_relative "../value_equality"

module Dev
  module Cli
    # A command's argv after parsing against its flag vocabulary
    # (FlagVocabulary#parse): the switches present, each value flag's
    # values in argv order, the positionals with the `--` terminator
    # consumed (the words after it kept apart as the trailing words too,
    # for a verb that hands them on to a process) — and the words as
    # typed, for the shapes that forward their argv to another process or
    # command. Immutable; equal by value.
    class ParsedArgs
      extend T::Sig
      include Dev::ValueEquality::Derived

      sig { returns(T::Array[String]) }
      attr_reader :words

      sig { returns(T::Array[String]) }
      attr_reader :positionals

      sig { returns(T::Array[String]) }
      attr_reader :trailing

      # @param words [Array<String>] the argv as typed, after the command path
      # @param positionals [Array<String>] the non-flag tokens, the trailing words last
      # @param switches [Array<String>] the valueless flags present, by name
      # @param values [Hash{String => Array<String>}] each value flag's
      #   values, in argv order
      # @param trailing [Array<String>] the words after the `--` terminator;
      #   empty when there is none
      sig do
        params(
          words: T::Array[String],
          positionals: T::Array[String],
          switches: T::Array[String],
          values: T::Hash[String, T::Array[String]],
          trailing: T::Array[String],
        ).void
      end
      def initialize(words: [], positionals: [], switches: [], values: {}, trailing: [])
        @words = T.let(words.freeze, T::Array[String])
        @positionals = T.let(positionals.freeze, T::Array[String])
        @switches = T.let(switches.freeze, T::Array[String])
        @values = T.let(values.freeze, T::Hash[String, T::Array[String]])
        @trailing = T.let(trailing.freeze, T::Array[String])
      end

      # This argv without its trailing words: what a verb that forwards
      # them (`dev run <target> -- <arg>…`) hands to the parts reading
      # positionals, so `dev run -- -NullRHI` selects a build from nothing
      # rather than from `-NullRHI`.
      #
      # @return [ParsedArgs]
      sig { returns(ParsedArgs) }
      def before_terminator
        return self if @trailing.empty?

        ParsedArgs.new(
          words: @words,
          positionals: T.must(@positionals[0...(@positionals.size - @trailing.size)]),
          switches: @switches,
          values: @values,
        )
      end

      # Whether the flag was given, as a switch or with a value.
      #
      # @param name [String] the flag as declared, e.g. "--org"
      # @return [Boolean]
      sig { params(name: String).returns(T::Boolean) }
      def flag?(name)
        @switches.include?(name) || @values.key?(name)
      end

      # The flag's value — the last one when repeated, as getopt does — or
      # nil when absent.
      #
      # @param name [String] the flag as declared, e.g. "--keep"
      # @return [String, nil]
      sig { params(name: String).returns(T.nilable(String)) }
      def value(name)
        @values[name]&.last
      end

      # Every value of the flag, in argv order; empty when absent.
      #
      # @param name [String] the flag as declared, e.g. "--group"
      # @return [Array<String>]
      sig { params(name: String).returns(T::Array[String]) }
      def values(name)
        @values.fetch(name, [])
      end

      # The flags among +flags+ this argv gave, spelled back as words in
      # the declared order — `--config dev --allow-stale` — for a command
      # that re-invokes itself elsewhere with a subset of what it was given
      # (a lifecycle verb on a remote host, its dispatch flags left out).
      # A value flag repeats once per value; a switch once.
      #
      # @param flags [Array<Flag>] the flags to carry over
      # @return [Array<String>]
      sig { params(flags: T::Array[Flag]).returns(T::Array[String]) }
      def spelling(flags)
        flags.flat_map do |flag|
          if flag.takes_value?
            values(flag.name).flat_map { |value| [flag.name, value] }
          else
            @switches.include?(flag.name) ? [flag.name] : []
          end
        end
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [state]
      end

      protected

      # @return [Array] the value this object is equal by
      sig do
        returns([T::Array[String], T::Array[String], T::Array[String], T::Hash[String, T::Array[String]], T::Array[String]])
      end
      def state
        [@words, @positionals, @switches, @values, @trailing]
      end
    end
  end
end

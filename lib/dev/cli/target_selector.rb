# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "flag"
require_relative "parsed_args"
require_relative "positional"

module Dev
  module Cli
    # What `dev build`, `dev run` and `dev package` make of their argv: one
    # Target. The positional is a target name or a pattern in the grammar
    # (`<declaration>[-<platform>[-<config>]]`); an axis the pattern leaves
    # out takes the declaration's first value — so `dev build cellbound-3d`
    # is the client's default platform and config, and bare `dev build` is
    # the first declaration's default target, which is why a project lists
    # its fast-loop declaration first. There is no flag form: the name is
    # the one way to say which target.
    #
    # The project's declarations are fixed for a run and constructor-owned;
    # the args are per call.
    class TargetSelector
      extend T::Sig

      # The positional's word, as every verb that names a target spells it.
      TARGET_POSITIONAL = "target"

      # The flags of every verb that names a target: none of its own; a verb
      # appends its own.
      FLAGS = T.let([].freeze, T::Array[Cli::Flag])

      # More than one positional: a verb acts on one target.
      class TooManyTargetsError < ArgumentError; end

      # @return [Array<Lifecycle::TargetDeclaration>] the project's declarations, in order
      sig { returns(T::Array[Lifecycle::TargetDeclaration]) }
      attr_reader :declarations

      # @param declarations [Array<Lifecycle::TargetDeclaration>] non-empty: the
      #   verbs exist only when the project declares targets
      sig { params(declarations: T::Array[Lifecycle::TargetDeclaration]).void }
      def initialize(declarations:)
        @declarations = declarations
      end

      # The positional every verb that names a target declares: the grammar,
      # and what the bare verb means — the first declaration's default
      # target, as #select resolves it.
      #
      # @return [Cli::Positional]
      sig { returns(Cli::Positional) }
      def positional
        Cli::Positional.new(
          TARGET_POSITIONAL, optional: true,
          desc: "the target, as `<name>[-<platform>[-<config>]]`; an omitted axis takes the first declared " \
            "(default: #{T.must(@declarations.first).default_target.name})",
        )
      end

      # The target the args name.
      #
      # @param args [Cli::ParsedArgs] parsed against the verb's own flags
      # @return [Lifecycle::Target]
      # @raise [TooManyTargetsError]
      # @raise [Lifecycle::TargetPattern::UnknownTargetError] and the grammar's
      #   other errors, for a name no declaration admits
      sig { params(args: Cli::ParsedArgs).returns(Lifecycle::Target) }
      def select(args)
        if args.positionals.size > 1
          raise TooManyTargetsError, "one target at a time: got #{args.positionals.map(&:inspect).join(", ")}"
        end

        name = args.positionals.first || T.must(@declarations.first).name
        Lifecycle::TargetPattern.parse(name, @declarations).default_target
      end
    end
  end
end

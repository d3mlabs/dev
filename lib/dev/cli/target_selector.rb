# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "flag"
require_relative "parsed_args"
require_relative "positional"

module Dev
  module Cli
    # What `dev build`, `dev run`, `dev package` and the release unit make
    # of their argv: one Target. The positional is a target name or a
    # pattern in the grammar (`<declaration>[-<platform>[-<config>]]`), and
    # it may be partial, or absent, exactly when what is left admits one
    # target: `dev build rspock` in any project, bare `dev build` in a
    # project declaring one target, `dev build cellbound-3d-steamworks`
    # when that declaration has one platform and one config. Several is a
    # refusal listing them — dev never picks between two values. There is
    # no flag form and no default: the name is the one way to say which
    # target.
    #
    # A verb narrows the candidates before the rule applies (`run` to the
    # declarations with a `run:` and the targets that execute here,
    # `package` to the packageable, the release unit to the release's),
    # so a partial name resolves against what the verb can act on.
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

      # A verb narrows the candidates: what it can act on, among the targets
      # the name admits.
      Narrowing = T.type_alias { T.proc.params(candidates: T::Array[Lifecycle::Target]).returns(T::Array[Lifecycle::Target]) }

      # More than one positional: a verb acts on one target.
      class TooManyTargetsError < ArgumentError; end

      # The name — or none — admits several targets the verb could act on.
      class AmbiguousTargetError < ArgumentError; end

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
      # and when it may be left partial or out.
      #
      # @return [Cli::Positional]
      sig { returns(Cli::Positional) }
      def positional
        Cli::Positional.new(
          TARGET_POSITIONAL, optional: true,
          desc: "the target, as `<name>[-<platform>[-<config>]]`; a partial name, or none, when it leaves one target",
        )
      end

      # The one target the args name, among what the verb can act on.
      #
      # @param args [Cli::ParsedArgs] parsed against the verb's own flags
      # @yield [candidates] the targets the name admits, in declaration
      #   order; returns what the verb can act on among them
      # @return [Lifecycle::Target]
      # @raise [TooManyTargetsError]
      # @raise [AmbiguousTargetError]
      # @raise [Lifecycle::TargetPattern::UnknownTargetError] and the grammar's
      #   other errors, for a name no declaration admits
      sig { params(args: Cli::ParsedArgs, narrow: T.nilable(Narrowing)).returns(Lifecycle::Target) }
      def select(args, &narrow)
        candidates = candidates(args)
        pool = narrow ? narrow.call(candidates) : candidates
        return T.must(pool.first) if pool.one?

        asked = args.positionals.first
        raise AmbiguousTargetError,
          "#{asked ? "'#{asked}' admits #{pool.size} targets" : "the project declares #{pool.size} targets"}: " \
            "#{pool.map(&:name).join(", ")} — name one"
      end

      # Every target the name admits: the pattern's, or every declared
      # target when there is no name. In declaration order.
      #
      # @param args [Cli::ParsedArgs]
      # @return [Array<Lifecycle::Target>]
      # @raise [TooManyTargetsError]
      # @raise [Lifecycle::TargetPattern::UnknownTargetError] and the grammar's other errors
      sig { params(args: Cli::ParsedArgs).returns(T::Array[Lifecycle::Target]) }
      def candidates(args)
        if args.positionals.size > 1
          raise TooManyTargetsError, "one target at a time: got #{args.positionals.map(&:inspect).join(", ")}"
        end

        name = args.positionals.first
        return @declarations.flat_map(&:targets) if name.nil?

        Lifecycle::TargetPattern.parse(name, @declarations).targets
      end
    end
  end
end

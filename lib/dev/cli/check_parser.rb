# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"

module Dev
  module Cli
    # Parses the dev.yml `commands: test:` and `commands: style:` entries
    # that carry `target:` into the project's **checks** — the dev.yml
    # boundary for a check, as ReleaseParser is for the release. With
    # targets declared, a `test` or `style` entry carrying `target:` is not
    # a command: it names the target `dev test` / `dev style` runs
    # (`dev run <target>`), in the one grammar and resolved under `run`'s
    # one-value rule, so the name may leave a platform open for the host to
    # settle but must spell a declared target with a `run:`. The entry says
    # that and nothing else: a `run:` beside it (the verb's body is the
    # target's), `commands:` (the verb has no children) or any other key is
    # refused with the fix named. A `test` or `style` without `target:`
    # stays the plain command it always was.
    #
    # Stateless: reusable across manifests, inputs arrive as method arguments.
    class CheckParser
      extend T::Sig

      # A check carries `run:` beside `target:` — but the target's `run:`
      # is its body, and the two cannot both be.
      class CheckBodyError < ArgumentError; end

      # A check carries `commands:` — the verb has no children.
      class CheckChildrenError < ArgumentError; end

      # A key that is neither `target` nor `desc`.
      class UnknownCheckKeyError < ArgumentError; end

      # `target:` present but not a target name.
      class InvalidCheckError < ArgumentError; end

      # `target:` names a declaration without a `run:` — nothing for the
      # check to run.
      class CheckNotRunnableError < ArgumentError; end

      # The verbs a `target:` may ride: the two checks every repo has
      # (`dev test`, `dev style`).
      CHECK_VERBS = T.let(["test", "style"].freeze, T::Array[String])
      TARGET_KEY = "target"
      RUN_KEY = "run"
      COMMANDS_KEY = "commands"
      # `desc` is read by nothing — the verb's row is dev's — but a project
      # may keep one beside `target:` as it does on every entry.
      ALLOWED_KEYS = T.let([TARGET_KEY, "desc"].freeze, T::Array[String])

      # The check verbs a raw `commands:` mapping declares with `target:` —
      # the shape of a check, which only means something once the project
      # declares targets (the loader refuses it otherwise), and which lifts
      # exactly those entries out of the command tree.
      #
      # @param raw_commands [Object] the `commands` value as YAML delivered it
      # @return [Array<String>] in CHECK_VERBS order; empty when none
      sig { params(raw_commands: T.untyped).returns(T::Array[String]) }
      def declared_checks(raw_commands)
        return [] unless raw_commands.is_a?(Hash)

        CHECK_VERBS.select do |verb|
          entry = raw_commands[verb]
          entry.is_a?(Hash) && entry.key?(TARGET_KEY)
        end
      end

      # Parse every check the mapping declares.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @param targets [Array<Lifecycle::TargetDeclaration>] the project's declared targets
      # @return [Hash{String => Lifecycle::TargetPattern}] verb → the target
      #   it runs, in CHECK_VERBS order
      # @raise [CheckBodyError]
      # @raise [CheckChildrenError]
      # @raise [UnknownCheckKeyError]
      # @raise [InvalidCheckError]
      # @raise [CheckNotRunnableError]
      # @raise [Lifecycle::TargetPattern::UnknownTargetError] and the grammar's
      #   other errors, for a name no target admits
      sig do
        params(raw_commands: T::Hash[T.untyped, T.untyped], targets: T::Array[Lifecycle::TargetDeclaration])
          .returns(T::Hash[String, Lifecycle::TargetPattern])
      end
      def parse_all(raw_commands, targets)
        declared_checks(raw_commands).to_h { |verb| [verb, parse(verb, raw_commands[verb], targets)] }
      end

      private

      # @param verb [String] `test` or `style`
      # @param entry [Hash] its mapping, carrying `target:`
      # @param targets [Array<Lifecycle::TargetDeclaration>]
      # @return [Lifecycle::TargetPattern]
      # @raise [CheckBodyError]
      # @raise [CheckChildrenError]
      # @raise [UnknownCheckKeyError]
      # @raise [InvalidCheckError]
      # @raise [CheckNotRunnableError]
      sig do
        params(verb: String, entry: T::Hash[T.untyped, T.untyped], targets: T::Array[Lifecycle::TargetDeclaration])
          .returns(Lifecycle::TargetPattern)
      end
      def parse(verb, entry, targets)
        reject_body!(verb, entry)
        raw = entry[TARGET_KEY]
        unless raw.is_a?(String) && !raw.strip.empty?
          raise InvalidCheckError,
            "command '#{verb}': `#{TARGET_KEY}:` names the target `dev #{verb}` runs (`#{TARGET_KEY}: snappy-tests`), got #{raw.inspect}"
        end

        pattern = Lifecycle::TargetPattern.parse(raw, targets)
        return pattern if pattern.declaration.runnable?

        raise CheckNotRunnableError,
          "command '#{verb}': `#{TARGET_KEY}: #{raw}` names a target without a `#{RUN_KEY}:` — `dev #{verb}` runs it, " \
            "so declare `#{RUN_KEY}:` on target '#{pattern.declaration}'"
      end

      # @param verb [String] `test` or `style`
      # @param entry [Hash] the check's mapping
      # @return [void]
      # @raise [CheckBodyError]
      # @raise [CheckChildrenError]
      # @raise [UnknownCheckKeyError]
      sig { params(verb: String, entry: T::Hash[T.untyped, T.untyped]).void }
      def reject_body!(verb, entry)
        if entry.key?(RUN_KEY)
          raise CheckBodyError,
            "command '#{verb}' declares `#{RUN_KEY}:` beside `#{TARGET_KEY}:`, but with a target named #{verb} is the " \
              "target's `#{RUN_KEY}:` — delete one: the `#{TARGET_KEY}:` to keep #{verb} a command, or the `#{RUN_KEY}:` " \
              "to run the target"
        end
        if entry.key?(COMMANDS_KEY)
          raise CheckChildrenError,
            "command '#{verb}' declares `#{COMMANDS_KEY}:` beside `#{TARGET_KEY}:`, but a check has no subcommands — " \
              "it runs its target"
        end

        unknown = entry.keys.map(&:to_s) - ALLOWED_KEYS
        return if unknown.empty?

        raise UnknownCheckKeyError,
          "command '#{verb}' declares #{unknown.map { |key| "`#{key}:`" }.join(", ")} beside `#{TARGET_KEY}:` — a check " \
            "declares only `#{TARGET_KEY}:` (the target it runs); where it runs is the target's `environment:`"
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/enrolled_runner"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/value_equality"

module Dev
  module Cli
    # Parses the dev.yml `runner_roles:` block into RunnerRole entries —
    # the dev.yml boundary for roles, as TargetDeclarationParser is for targets. One
    # entry per key, in one of two shapes:
    #
    #   agent:                                   # a declaration (RunnerRole::Declaration)
    #     labels: [ai-ask, ai-build]
    #     group: ai-flow                         # or { name: ai-flow, visibility: all }
    #     confined: true
    #   agent:                                   # a reference (RunnerRole::Reference)
    #     from: d3mlabs/ai-flow
    #
    # Coerced at the boundary: the labels a list of strings, the group a
    # name or a `{ name:, visibility: }` mapping, `confined:` a boolean
    # (RunnerRole::Confinement; the retired `job_identity:` is refused
    # naming it), `from:` an owner/repo. A `workflows:` key pins nothing:
    # which workflows may use a group's runners is the group owner's,
    # declared in the fleet repo's pools file (plans#105); a declaration
    # still carrying the key is read with the key discarded, under a
    # notice on +err+ naming the pools file, for one release. `from:`
    # stands alone: a reference borrows the shape as the declaring
    # project states it, so `from:` beside `labels:`, `group:` or any
    # other key is refused naming the key.
    #
    # The same grammar reads one role's file in a roles archive
    # (RoleArchiveLoader): the file's document is the entry's mapping, the
    # file's stem its key.
    #
    # The declaration is checked against RunnerRole.declared's rules once,
    # with a stand-in binding, so a bad name or an empty label list is
    # refused at parse time.
    #
    # Stateless: reusable across manifests, inputs arrive as method
    # arguments; the notice's stream is the one fixed collaborator.
    class RunnerRoleParser
      extend T::Sig
      include Dev::ValueEquality::Derived

      # `runner_roles:` declares a role that cannot be (RunnerRole.declared's
      # rules), or not in a declaration's or a reference's shape.
      class RunnerRoleError < RuntimeError; end

      # The key that makes an entry a reference: the declaring project's repo.
      FROM_KEY = "from"

      # The key `confined:` replaced (plans#95): `job_identity: <user>` let
      # a repo name a host's user. Refused by name, never ignored — a
      # declaration still spelling it would otherwise register unconfined.
      RETIRED_CONFINEMENT_KEY = "job_identity"

      # The key that carried a role's workflow pins before plans#105 made
      # them the group's (`workflows:` under the group key of the fleet's
      # pools file). Read as nothing, with a notice, for one release.
      RETIRED_WORKFLOWS_KEY = "workflows"

      # @param err [IO, StringIO] where the one-release notice for `workflows:` goes
      sig { params(err: T.any(IO, StringIO)).void }
      def initialize(err: $stderr)
        @err = err
      end

      # @param raw [Object, nil] the `runner_roles` block as YAML gave it
      # @return [Hash{String => Dev::RunnerRole::Entry}]
      # @raise [RunnerRoleError]
      sig { params(raw: T.untyped).returns(T::Hash[String, Dev::RunnerRole::Entry]) }
      def parse_all(raw)
        return {} unless raw.is_a?(Hash)

        raw.to_h do |name, body|
          raise RunnerRoleError, "dev.yml runner_roles: `#{name}` needs a mapping — `#{name}: { labels: [ue, gpu] }`" unless body.is_a?(Hash)

          [name.to_s, body.key?(FROM_KEY) ? parse_reference(name, body) : parse_declaration(name, body)]
        end
      end

      # The grammar keeps no state: two parsers noticing on one stream are the same parser.
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@err]
      end

      private

      # @param name [Object] the role's key
      # @param body [Hash] the entry's mapping
      # @return [Dev::RunnerRole::Declaration]
      # @raise [RunnerRoleError]
      sig { params(name: T.untyped, body: T::Hash[T.untyped, T.untyped]).returns(Dev::RunnerRole::Declaration) }
      def parse_declaration(name, body)
        notice_retired_workflows(name, body)
        declaration = Dev::RunnerRole::Declaration.new(
          name: name.to_s,
          labels: labels(name, body["labels"]),
          group: group_name(name, body["group"]),
          visibility: visibility(name, body["group"]),
          confinement: confinement(name, body),
        )
        validate_declaration!(declaration)
        declaration
      end

      # The one-release notice for a declaration still carrying
      # `workflows:`: the key pins nothing now, and the pins it spelled are
      # the group owner's, in the fleet repo's pools file.
      #
      # @param name [Object] the role's key
      # @param body [Hash] the entry's mapping
      # @return [void]
      sig { params(name: T.untyped, body: T::Hash[T.untyped, T.untyped]).void }
      def notice_retired_workflows(name, body)
        return unless body.key?(RETIRED_WORKFLOWS_KEY)

        @err.puts "dev: runner role '#{name}' declares `#{RETIRED_WORKFLOWS_KEY}:`, which pins nothing — which workflows may use " \
          "a group's runners is the group owner's, declared in the fleet repo's pools file (`#{RETIRED_WORKFLOWS_KEY}:` under the " \
          "group key, #{Dev::RunnerRole::FLEET_PLAN}); the key is ignored for one release — delete it"
      end

      # A reference: `from:` and nothing else. A key beside it would retype
      # part of the shape the reference borrows, so it is refused naming
      # the key and both ways out.
      #
      # @param name [Object] the role's key
      # @param body [Hash] the entry's mapping, carrying `from:`
      # @return [Dev::RunnerRole::Reference]
      # @raise [RunnerRoleError]
      sig { params(name: T.untyped, body: T::Hash[T.untyped, T.untyped]).returns(Dev::RunnerRole::Reference) }
      def parse_reference(name, body)
        retyped = body.keys.map(&:to_s) - [FROM_KEY]
        unless retyped.empty?
          raise RunnerRoleError,
            "dev.yml runner_roles: `#{name}` references another project's declaration (`#{FROM_KEY}:`) and also declares " \
              "`#{retyped.join("`, `")}` — a referenced role borrows its shape as declared there; drop `#{FROM_KEY}:` to " \
              "declare the role here, or `#{retyped.join("`, `")}` to reference it"
        end

        from = body[FROM_KEY]
        unless from.is_a?(String) && !from.empty?
          raise RunnerRoleError,
            "dev.yml runner_roles: `#{name}` needs `#{FROM_KEY}:` as the declaring project's owner/repo — `#{name}: { #{FROM_KEY}: d3mlabs/ai-flow }`"
        end

        Dev::RunnerRole::Reference.new(name: name.to_s, declaring_repo: from)
      rescue Dev::EnrolledRunner::MalformedRepoError => e
        raise RunnerRoleError, "dev.yml runner_roles: `#{name}` `#{FROM_KEY}:` #{e.message}"
      end

      # @param name [Object] the role's key
      # @param raw [Object] the `labels:` value
      # @return [Array<String>]
      # @raise [RunnerRoleError]
      sig { params(name: T.untyped, raw: T.untyped).returns(T::Array[String]) }
      def labels(name, raw)
        return raw if raw.is_a?(Array) && raw.all?(String)

        raise RunnerRoleError, "dev.yml runner_roles: `#{name}` needs a `labels:` list — `#{name}: { labels: [ue, gpu] }`"
      end

      # @param name [Object] the role's key
      # @param raw [Object] the `group:` value: nil, a name, or `{ name:, visibility: }`
      # @return [String, nil]
      # @raise [RunnerRoleError]
      sig { params(name: T.untyped, raw: T.untyped).returns(T.nilable(String)) }
      def group_name(name, raw)
        return nil if raw.nil?
        return raw if raw.is_a?(String) && !raw.empty?
        return raw["name"] if raw.is_a?(Hash) && raw["name"].is_a?(String) && !raw["name"].empty?

        raise RunnerRoleError,
          "dev.yml runner_roles: `#{name}` has a `group:` that is neither a name nor `{ name: <group>, visibility: selected | all }`"
      end

      # @param name [Object] the role's key
      # @param raw [Object] the `group:` value
      # @return [String] GitHub's visibility; `selected` unless the mapping says `all`
      # @raise [RunnerRoleError]
      sig { params(name: T.untyped, raw: T.untyped).returns(String) }
      def visibility(name, raw)
        return Dev::RunnerGroupContract::SELECTED unless raw.is_a?(Hash) && raw.key?("visibility")

        visibility = raw["visibility"]
        return visibility if Dev::RunnerGroupContract::VISIBILITIES.include?(visibility)

        raise RunnerRoleError,
          "dev.yml runner_roles: `#{name}` group visibility is #{visibility.inspect} — " \
            "one of #{Dev::RunnerGroupContract::VISIBILITIES.join(" | ")}"
      end

      # `confined:`, a boolean; absent is an unconfined role. The retired
      # `job_identity:` is refused whatever it says: the confined identity
      # is one name on every host (RunnerRole::Confinement::USER), so no
      # declaration names one, and a key read as nothing would register a
      # confined role unconfined.
      #
      # @param name [Object] the role's key
      # @param body [Hash] the entry's mapping
      # @return [Dev::RunnerRole::Confinement]
      # @raise [RunnerRoleError]
      sig { params(name: T.untyped, body: T::Hash[T.untyped, T.untyped]).returns(Dev::RunnerRole::Confinement) }
      def confinement(name, body)
        confined_key = Dev::RunnerRole::Confinement::KEY
        if body.key?(RETIRED_CONFINEMENT_KEY)
          raise RunnerRoleError,
            "dev.yml runner_roles: `#{name}` declares `#{RETIRED_CONFINEMENT_KEY}:`, a retired key — the confined identity is " \
              "`#{Dev::RunnerRole::Confinement::USER}` on every host (one record, one sudoers drop-in, one reading in `dev runner " \
              "status`), so no declaration names it; declare `#{confined_key}: true` instead"
        end

        confined = body[confined_key]
        return Dev::RunnerRole::Confinement::NONE if confined.nil? || confined == false
        return Dev::RunnerRole::Confinement::CONFINED if confined == true

        raise RunnerRoleError,
          "dev.yml runner_roles: `#{name}` has a `#{confined_key}:` that is not true or false — a role's work step runs confined " \
            "(as #{Dev::RunnerRole::Confinement::USER}) or it does not"
      end

      # The rules a declaration must satisfy regardless of the project it
      # binds to: its name is no builtin's (RunnerRole::BUILTIN_NAMES —
      # dev's own roles, which a pool names and `register --role <name>
      # --labels …` enrolls) and its labels (RunnerRole.declared).
      #
      # @param declaration [Dev::RunnerRole::Declaration]
      # @return [void]
      # @raise [RunnerRoleError]
      sig { params(declaration: Dev::RunnerRole::Declaration).void }
      def validate_declaration!(declaration)
        if Dev::RunnerRole::BUILTIN_NAMES.include?(declaration.name)
          raise RunnerRoleError,
            "dev.yml runner_roles: `#{declaration.name}` is dev's builtin #{declaration.name} role — declared by no project, " \
              "named by a fleet's pool (`role: #{declaration.name}` with its own `labels:`) and enrolled with `dev runner register " \
              "--role #{declaration.name} --labels …`; a dev.yml role needs another name"
        end

        # A stand-in repo and version: the binding is register's business,
        # the name and label rules are checked here.
        declaration.bind(repo: "owner/repo", version: "0.0.0")
      rescue Dev::RunnerRole::DeclarationError => e
        raise RunnerRoleError, "dev.yml runner_roles: #{e.message}"
      end
    end
  end
end

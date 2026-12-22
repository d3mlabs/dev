# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Agent
    # Which model a session is set to, and where the answer came from: the
    # one resolution `dev agent run` and `dev plan build-node` share, so the
    # summary line and the `--json` stream's first event name the same id
    # for the same reason. Highest first:
    #
    #   1. DEV_AGENT_MODEL — the ops escape hatch on a host
    #   2. `--model` — the verb's flag
    #   3. the caller's — a node's `model:`, passed by `build-node`
    #   4. the project's — `agent: models: <verb>` in the checkout's dev.yml
    #   5. the deployment's — `agent.models.default`, a model of the org's
    #      provider: skipped, with a notice, on a machine whose provider is
    #      not the org's (ModelSelection.resolve's `provider_is_deployments`)
    #   6. the provider's default — nil rides the agent's own
    #
    # Absence exists inside the chain and ends at 6: a nil id is the
    # agent's account default, named as such. Whether the id exists on the
    # provider is the session's to say (Client#select_model), loudly.
    class ModelSelection
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The env override, read here alone.
      ENV_VAR = "DEV_AGENT_MODEL"

      # Where a selection came from, in precedence order.
      class Source < T::Enum
        enums do
          Env = new("DEV_AGENT_MODEL")
          Flag = new("--model")
          Caller = new("the caller")
          Project = new("dev.yml agent.models")
          Deployment = new("agent.models.default")
          Provider = new("the provider's default")
        end
      end

      # The model id; nil for the agent's own default.
      sig { returns(T.nilable(String)) }
      attr_reader :id

      sig { returns(Source) }
      attr_reader :source

      # Why the deployment's default was passed over, when it was.
      sig { returns(T.nilable(String)) }
      attr_reader :notice

      # @param id [String, nil]
      # @param source [Source]
      # @param notice [String, nil]
      sig { params(id: T.nilable(String), source: Source, notice: T.nilable(String)).void }
      def initialize(id:, source:, notice: nil)
        @id = id
        @source = source
        @notice = notice
      end

      class << self
        extend T::Sig

        # @param flag [String, nil] `--model`
        # @param caller [String, nil] the caller's model
        # @param project [String, nil] the checkout's `agent: models: <verb>`
        # @param deployment [String, nil] `agent.models.default`
        # @param provider_default [String, nil] the catalogue row's `default_model`
        # @param provider_is_deployments [Boolean] whether the provider in
        #   effect is the one the deployment names; false passes the
        #   deployment's model over
        # @param provider_name [String] the provider in effect, for the notice
        # @param deployment_provider [String, nil] the deployment's, for the notice
        # @param env [Hash{String => String}] the process environment
        # @return [ModelSelection]
        sig do
          params(
            flag: T.nilable(String),
            caller: T.nilable(String),
            project: T.nilable(String),
            deployment: T.nilable(String),
            provider_default: T.nilable(String),
            provider_is_deployments: T::Boolean,
            provider_name: String,
            deployment_provider: T.nilable(String),
            env: T::Hash[String, T.nilable(String)],
          ).returns(ModelSelection)
        end
        def resolve(flag:, caller:, project:, deployment:, provider_default:, provider_is_deployments:, provider_name:,
                    deployment_provider: nil, env: ENV.to_h)
          from_env = present(env[ENV_VAR])
          return new(id: from_env, source: Source::Env) if from_env
          return new(id: T.must(present(flag)), source: Source::Flag) if present(flag)
          return new(id: T.must(present(caller)), source: Source::Caller) if present(caller)
          return new(id: T.must(present(project)), source: Source::Project) if present(project)

          if present(deployment)
            return new(id: T.must(present(deployment)), source: Source::Deployment) if provider_is_deployments

            notice = "agent.models.default (#{deployment}) is a model of the deployment's provider " \
              "(#{deployment_provider || "none"}); this machine's is #{provider_name} — using its default"
            return new(id: provider_default, source: Source::Provider, notice: notice)
          end

          new(id: provider_default, source: Source::Provider)
        end

        private

        # @param value [String, nil]
        # @return [String, nil] the value, blank counting as unset
        sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
        def present(value)
          value && !value.strip.empty? ? value.strip : nil
        end
      end

      # The summary's word for the selection: the id and its source, or
      # that the provider's current model runs — the run's result names it.
      #
      # @return [String]
      sig { returns(String) }
      def label
        id = @id
        id ? "#{id} (#{@source.serialize})" : "the provider's current model"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@id, @source, @notice]
      end
    end
  end
end

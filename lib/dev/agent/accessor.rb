# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require_relative "../settings"
require_relative "catalogue"
require_relative "installation"
require_relative "model_selection"
require_relative "permission_policy"
require_relative "project_policy"
require_relative "provider"
require_relative "run_result"
require_relative "session"
require_relative "spawner"
require_relative "stream"

module Dev
  module Agent
    # Dispatch for `dev agent …`: the ACP client over the configured
    # provider, and the one place that turns the layers — the deployment's
    # `agent.provider`, the catalogue, the checkout's `agent:` policy, the
    # model's precedence — into a run. `dev plan build-node` runs through
    # the same object in-process, handing in the node's model as the
    # caller's and its own verb for the project's `agent: models:`.
    #
    # A verb whose stdout a caller reads: in the terminal form the agent's
    # final text is what stdout carries, every other line goes to `err`;
    # with `--json` stdout is the event stream (Stream).
    class Accessor
      extend T::Sig

      # RuntimeError so the dispatch boundary's clean-error rescue prints
      # the message instead of a backtrace.
      class UsageError < RuntimeError; end

      # No layer names a provider: there is no agent to run.
      class NoProviderError < RuntimeError; end

      # The verb `dev agent run` is, for the project's `agent: models:`.
      RUN_VERB = "run"

      # @param settings [Dev::Settings] the layered settings
      # @param installation [Installation] the PATH probe for the provider's command
      # @param spawner [Spawner] the process boundary
      # @param sleeper [#call] what waits before a transport resume
      # @param environment [Hash{String => String}] the process environment
      #   (DEV_AGENT_MODEL, the MCP servers' pass-through variables)
      sig do
        params(
          settings: Dev::Settings,
          installation: Installation,
          spawner: Spawner,
          sleeper: T.proc.params(seconds: Integer).void,
          environment: T::Hash[String, T.nilable(String)],
        ).void
      end
      def initialize(settings: Dev::Settings.new, installation: Installation.new, spawner: Spawner.new,
                     sleeper: Session::DEFAULT_SLEEPER, environment: ENV.to_h)
        @settings = settings
        @installation = installation
        @spawner = spawner
        @sleeper = sleeper
        @environment = environment
      end

      # The provider the layers name, when they name one: `agent.provider`
      # resolved through the layers, fetched from the catalogue (the
      # shipped rows under the layers' `agent.providers`). Nil is the
      # unconfigured machine — a state the host converge reports, not a
      # failure; a verb that needs a provider asks #provider.
      #
      # @return [Provider, nil]
      # @raise [Catalogue::UnknownProviderError] when the name is no row
      # @raise [Provider::MalformedProviderError] when the row is not a provider
      sig { returns(T.nilable(Provider)) }
      def configured_provider
        name = @settings.agent_provider
        name && catalogue.fetch(name)
      end

      # The provider in effect.
      #
      # @return [Provider]
      # @raise [NoProviderError] when no layer names one
      # @raise [Catalogue::UnknownProviderError, Provider::MalformedProviderError] as #configured_provider
      sig { returns(Provider) }
      def provider
        configured_provider || raise(
          NoProviderError,
          "no agent provider configured — set `#{Dev::Settings::AGENT_PROVIDER_KEY}` (dev config set " \
            "#{Dev::Settings::AGENT_PROVIDER_KEY} <name>, or DEV_AGENT_PROVIDER) to a catalogue entry: " \
            "#{catalogue.names.join(", ")}",
        )
      end

      # The provider in effect, present on this machine — what every verb
      # that drives an agent asks before spawning, and refuses on with
      # the catalogue's install line.
      #
      # @return [Provider]
      # @raise [Session::ProviderMissingError] when the command is not on PATH
      # @raise [NoProviderError, Catalogue::UnknownProviderError, Provider::MalformedProviderError] as #provider
      sig { returns(Provider) }
      def installed_provider
        resolved = provider
        raise Session::ProviderMissingError, resolved unless @installation.present?(resolved)

        resolved
      end

      # `dev agent run <prompt-file> --cwd <dir> [--model <id>] [--force]
      # [--json] [--resume <session>]` — one prompt to completion.
      #
      # @param prompt_file [String] the prompt's file
      # @param cwd [String] the checkout the agent works in
      # @param model [String, nil] `--model`
      # @param force [Boolean] allow every permission request (the pass may change the checkout)
      # @param json [Boolean] stream NDJSON events on `out` instead of the terminal form
      # @param resume [String, nil] a session to load
      # @param caller_model [String, nil] the caller's model (a node's `model:`)
      # @param verb [String] the verb the project's `agent: models:` is read for
      # @param out [IO, StringIO] stdout
      # @param err [IO, StringIO] stderr
      # @return [RunResult]
      # @raise [UsageError] a prompt file or cwd that is not there
      # @raise [NoProviderError, Catalogue::UnknownProviderError, Provider::MalformedProviderError] as #provider
      # @raise [Session::ProviderMissingError] the command is not on PATH
      # @raise [ProjectPolicy::MalformedPolicyError, McpServer::MalformedServerError] the checkout's `agent:` block
      # @raise [Session::TransportError, Session::RunFailedError, Client::UnknownModelError, Client::ModelSelectionUnsupportedError] the run
      sig do
        params(
          prompt_file: String,
          cwd: String,
          model: T.nilable(String),
          force: T::Boolean,
          json: T::Boolean,
          resume: T.nilable(String),
          caller_model: T.nilable(String),
          verb: String,
          out: T.any(IO, StringIO),
          err: T.any(IO, StringIO),
        ).returns(RunResult)
      end
      def run(prompt_file, cwd:, model: nil, force: false, json: false, resume: nil, caller_model: nil, verb: RUN_VERB,
              out: $stdout, err: $stderr)
        run_prompt(
          read_prompt(prompt_file), cwd: cwd, model: model, force: force, json: json, resume: resume,
          caller_model: caller_model, verb: verb, out: out, err: err,
        )
      end

      # The same pass over a prompt already in hand — what `dev plan
      # build-node` hands in after assembling a node's brief. Parameters
      # and errors as #run, less the prompt file's.
      #
      # @param prompt [String] the prompt text
      # @param cwd [String] the checkout the agent works in
      # @param model [String, nil] `--model`
      # @param force [Boolean] allow every permission request
      # @param json [Boolean] stream NDJSON events on `out`
      # @param resume [String, nil] a session to load
      # @param caller_model [String, nil] the caller's model
      # @param verb [String] the verb the project's `agent: models:` is read for
      # @param out [IO, StringIO] stdout
      # @param err [IO, StringIO] stderr
      # @return [RunResult]
      # @raise [UsageError] an empty prompt or a cwd that is not there
      sig do
        params(
          prompt: String,
          cwd: String,
          model: T.nilable(String),
          force: T::Boolean,
          json: T::Boolean,
          resume: T.nilable(String),
          caller_model: T.nilable(String),
          verb: String,
          out: T.any(IO, StringIO),
          err: T.any(IO, StringIO),
        ).returns(RunResult)
      end
      def run_prompt(prompt, cwd:, model: nil, force: false, json: false, resume: nil, caller_model: nil, verb: RUN_VERB,
                     out: $stdout, err: $stderr)
        raise UsageError, "the prompt is empty" if prompt.strip.empty?

        root = Pathname(cwd).expand_path
        raise UsageError, "no such directory: #{cwd}" unless root.directory?

        resolved = installed_provider
        policy = ProjectPolicy.load(root)
        selection = select_model(resolved, flag: model, caller: caller_model, project: policy.model_for(verb))
        stream = json ? JsonStream.new(out: out) : TextStream.new(out: out, err: err)
        stream.start(provider: resolved.name, model: selection, resume: resume)
        notice = selection.notice
        stream.notice(notice) if notice

        Session.new(
          provider: resolved, stream: stream, permission_policy: PermissionPolicy.new(force: force),
          spawner: @spawner, sleeper: @sleeper,
        ).run(
          prompt: prompt, cwd: root.to_s, model: selection, resume: resume,
          mcp_servers: policy.mcp_allow.map { |server| server.to_acp(@environment) },
        )
      end

      private

      # @return [Catalogue] the shipped rows under the layers' custom ones
      sig { returns(Catalogue) }
      def catalogue
        @catalogue ||= T.let(Catalogue.new(custom: @settings.agent_providers), T.nilable(Catalogue))
      end

      # @param prompt_file [String]
      # @return [String]
      # @raise [UsageError]
      sig { params(prompt_file: String).returns(String) }
      def read_prompt(prompt_file)
        path = Pathname(prompt_file)
        raise UsageError, "no such prompt file: #{prompt_file}" unless path.file?

        prompt = path.read
        raise UsageError, "the prompt file is empty: #{prompt_file}" if prompt.strip.empty?

        prompt
      end

      # The one model resolution (ModelSelection.resolve), fed from the
      # layers. A default the system layer set is the deployment's — a
      # model of the org's provider — and counts only when the provider in
      # effect is the one the deployment names; a default ENV or the user
      # file set is this machine's own and always counts.
      #
      # @param resolved [Provider] the provider in effect
      # @param flag [String, nil]
      # @param caller [String, nil]
      # @param project [String, nil]
      # @return [ModelSelection]
      sig { params(resolved: Provider, flag: T.nilable(String), caller: T.nilable(String), project: T.nilable(String)).returns(ModelSelection) }
      def select_model(resolved, flag:, caller:, project:)
        default, default_source = @settings.lookup(Dev::Settings::AGENT_DEFAULT_MODEL_KEY)
        deployment_provider = @settings.deployment_agent_provider
        ModelSelection.resolve(
          flag: flag, caller: caller, project: project,
          deployment: default,
          provider_default: resolved.default_model,
          provider_is_deployments: default_source != :system || deployment_provider.nil? || deployment_provider == resolved.name,
          provider_name: resolved.name,
          deployment_provider: deployment_provider,
          env: @environment,
        )
      end
    end
  end
end

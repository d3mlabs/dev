# typed: strict
# frozen_string_literal: true

require "dev/agent"
require "dev/cli/command"

module Dev
  module Cli
    module Builtins
      # `dev agent run <prompt-file> --cwd <dir> [--model <id>] [--force]
      # [--json] [--resume <session>]`: one prompt to completion over ACP
      # against the configured provider. Host-global: the provider is the
      # deployment's, the checkout the agent works in is `--cwd`, so the
      # verb runs from anywhere.
      class AgentRunCommand < BuiltinCommand
        extend T::Sig

        CWD_FLAG = "--cwd"
        MODEL_FLAG = "--model"
        FORCE_FLAG = "--force"
        JSON_FLAG = "--json"
        RESUME_FLAG = "--resume"
        USAGE = T.let(
          "usage: dev agent run <prompt-file> #{CWD_FLAG} <dir> [#{MODEL_FLAG} <id>] [#{FORCE_FLAG}] [#{JSON_FLAG}] " \
            "[#{RESUME_FLAG} <session>]".freeze,
          String,
        )

        sig { params(accessor: Dev::Agent::Accessor, out: T.any(IO, StringIO), err: T.any(IO, StringIO)).void }
        def initialize(accessor: Dev::Agent::Accessor.new, out: $stdout, err: $stderr)
          super()
          @accessor = accessor
          @out = out
          @err = err
        end

        sig { override.returns(String) }
        def desc
          "Run one prompt to completion through the configured ACP agent provider"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        # The verb drives another process and runs headlessly from jobs,
        # where a staleness warning would only add noise.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("prompt-file", desc: "the file holding the prompt")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(CWD_FLAG, takes_value: true, desc: "the checkout the agent works in (required)"),
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the model id; else DEV_AGENT_MODEL, dev.yml agent.models, agent.models.default, the provider's"),
            Cli::Flag.new(FORCE_FLAG, desc: "allow every permission request, not only read-only tool kinds"),
            Cli::Flag.new(JSON_FLAG, desc: "stream every session/update and dev's decision/resume events as NDJSON on stdout"),
            Cli::Flag.new(RESUME_FLAG, takes_value: true, desc: "load this session instead of opening a fresh one (when the agent can)"),
          ]
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          prompt_file = args.positionals.first
          cwd = args.value(CWD_FLAG)
          raise Dev::Agent::Accessor::UsageError, USAGE unless args.positionals.size == 1 && prompt_file && cwd

          @accessor.run(
            prompt_file, cwd: cwd, model: args.value(MODEL_FLAG), force: args.flag?(FORCE_FLAG), json: args.flag?(JSON_FLAG),
            resume: args.value(RESUME_FLAG), out: @out, err: @err,
          )
        end
      end
    end
  end
end

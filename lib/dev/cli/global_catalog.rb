# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/cli/builtins/agent_run_command"
require "dev/cli/builtins/cd_command"
require "dev/cli/builtins/clone_command"
require "dev/cli/builtins/config_get_command"
require "dev/cli/builtins/config_list_command"
require "dev/cli/builtins/config_set_command"
require "dev/cli/builtins/cred_get_command"
require "dev/cli/builtins/cred_set_command"
require "dev/cli/builtins/engine_down_command"
require "dev/cli/builtins/engine_status_command"
require "dev/cli/builtins/engine_up_command"
require "dev/cli/builtins/learnings_init_command"
require "dev/cli/builtins/learnings_invariants_command"
require "dev/cli/builtins/learnings_status_command"
require "dev/cli/builtins/learnings_sync_command"
require "dev/cli/builtins/plan_apply_workflows_command"
require "dev/cli/builtins/plan_build_command"
require "dev/cli/builtins/plan_build_driver_command"
require "dev/cli/builtins/plan_build_node_command"
require "dev/cli/builtins/plan_drive_command"
require "dev/cli/builtins/plan_graph_command"
require "dev/cli/builtins/plan_hold_command"
require "dev/cli/builtins/plan_hook_after_edit_command"
require "dev/cli/builtins/plan_init_command"
require "dev/cli/builtins/plan_link_command"
require "dev/cli/builtins/plan_new_command"
require "dev/cli/builtins/plan_open_command"
require "dev/cli/builtins/plan_pull_command"
require "dev/cli/builtins/plan_push_command"
require "dev/cli/builtins/plan_resume_command"
require "dev/cli/builtins/plan_rework_command"
require "dev/cli/builtins/plan_split_command"
require "dev/cli/builtins/plan_status_command"
require "dev/cli/builtins/plan_stop_command"
require "dev/cli/builtins/plan_watch_command"
require "dev/cli/builtins/skills_status_command"
require "dev/cli/builtins/skills_sync_command"
require "dev/cli/builtins/version_command"
require "dev/cd"
require "dev/clone"
require "dev/cli/command"
require "dev/config_accessor"
require "dev/credential_accessor"

module Dev
  module Cli
    # The global builtins — the commands that must not require a dev.yml:
    #
    # - `agent`     — host-global (the ACP provider is the deployment's; the
    #                 checkout the agent works in is the verb's --cwd)
    # - `cd`        — host-global (jumps between checkouts; also its hidden
    #                 --resolve / --candidates plumbing)
    # - `clone`     — host-global (clones into the canonical checkout layout
    #                 under $DEV_CD_ROOT; on a fresh machine it runs before any
    #                 project exists)
    # - `config`    — host-global (settings live under XDG / ~/.config/dev)
    # - `cred`      — host-global (credentials live under XDG / ~/.config/dev)
    # - `plan`      — workspace-global (plans live in the enclosing workspace,
    #                 no project config is read)
    # - `learnings` — host-global (the machine cache of the knowledge repo
    #                 lives under XDG / ~/.local/share/dev)
    # - `skills`    — host-global (the user-global channels exist everywhere;
    #                 the project's gem channel joins inside a checkout)
    # - `version`   — binary-global (what this dev is, wherever it runs)
    #
    # Built in one place so the two composition roots that need it —
    # GlobalDispatch, which runs these from any directory, and the Runner,
    # which lists them in a project's help — can never disagree about what
    # exists or how it is described.
    class GlobalCatalog
      extend T::Sig

      # @param agent_accessor [Dev::Agent::Accessor]
      # @param cd_accessor [Dev::Cd::Accessor]
      # @param clone_accessor [Dev::Clone::Accessor]
      # @param config_accessor [Dev::ConfigAccessor]
      # @param cred_accessor [Dev::CredentialAccessor]
      # @param out [IO, StringIO] where the leaves print
      sig do
        params(
          agent_accessor: Dev::Agent::Accessor,
          cd_accessor: Dev::Cd::Accessor,
          clone_accessor: Dev::Clone::Accessor,
          config_accessor: Dev::ConfigAccessor,
          cred_accessor: Dev::CredentialAccessor,
          out: T.any(IO, StringIO),
        ).void
      end
      def initialize(agent_accessor: Dev::Agent::Accessor.new, cd_accessor: Dev::Cd::Accessor.new,
                     clone_accessor: Dev::Clone::Accessor.new, config_accessor: Dev::ConfigAccessor.new,
                     cred_accessor: Dev::CredentialAccessor.new, out: $stdout)
        @agent_accessor = agent_accessor
        @cd_accessor = cd_accessor
        @clone_accessor = clone_accessor
        @config_accessor = config_accessor
        @cred_accessor = cred_accessor
        @out = out
        @commands = T.let(nil, T.nilable(T::Hash[String, Command]))
      end

      # The global command tree, keyed by top-level name. Built once per
      # catalog: the same instances serve dispatch and listing.
      #
      # @return [Hash{String => Command}]
      sig { returns(T::Hash[String, Command]) }
      def commands
        @commands ||= {
          "agent" => CommandGroup.new(
            path: ["agent"],
            desc: "Drive the configured ACP agent provider",
            category: Command::Category::Workflow,
            children: {
              "run" => Builtins::AgentRunCommand.new(accessor: @agent_accessor, out: @out),
            },
          ),
          "cd" => Builtins::CdCommand.new(accessor: @cd_accessor),
          "clone" => Builtins::CloneCommand.new(accessor: @clone_accessor),
          "config" => CommandGroup.new(
            path: ["config"],
            desc: "Manage dev settings",
            category: Command::Category::Workflow,
            children: {
              "list" => Builtins::ConfigListCommand.new(accessor: @config_accessor, out: @out),
              "get" => Builtins::ConfigGetCommand.new(accessor: @config_accessor, out: @out),
              "set" => Builtins::ConfigSetCommand.new(accessor: @config_accessor, out: @out),
            },
          ),
          "cred" => CommandGroup.new(
            path: ["cred"],
            desc: "Resolve and store credentials",
            category: Command::Category::Workflow,
            children: {
              "get" => Builtins::CredGetCommand.new(accessor: @cred_accessor, out: @out),
              "set" => Builtins::CredSetCommand.new(accessor: @cred_accessor),
            },
          ),
          # The engine is machine state (one per user, shared by every
          # project), so its lifecycle is global; inside a project `up` sizes
          # it from the repo's hint.
          "engine" => CommandGroup.new(
            path: ["engine"],
            desc: "Manage the container engine",
            category: Command::Category::Environment,
            children: {
              "up" => Builtins::EngineUpCommand.new(out: @out),
              "down" => Builtins::EngineDownCommand.new(out: @out),
              "status" => Builtins::EngineStatusCommand.new(out: @out),
            },
          ),
          "learnings" => CommandGroup.new(
            path: ["learnings"],
            # Read path only, by design (dev = materialization). The detail line
            # tells a reader looking for an "add" verb where capture lives.
            desc: "The learnings read path: org knowledge cache, skill links, invariants\n" \
              "Capture is agent-driven, not a dev verb: the capture-learning skill in a Cursor session, " \
              "or ai-flow's /learn on GitHub — both open a proposal PR; human merge is the gate.",
            category: Command::Category::Workflow,
            children: {
              "sync" => Builtins::LearningsSyncCommand.new,
              "status" => Builtins::LearningsStatusCommand.new,
              "invariants" => Builtins::LearningsInvariantsCommand.new(out: @out),
              "init" => Builtins::LearningsInitCommand.new,
            },
          ),
          "skills" => CommandGroup.new(
            path: ["skills"],
            desc: "Skill materialization: every channel dev links into an agent's discovery roots\n" \
              "Channels: dev's own shipped set and the org knowledge corpus (user-global), " \
              "the project's locked gem set (project-scoped under .agents/skills/dev/, self-ignoring).",
            category: Command::Category::Workflow,
            children: {
              "status" => Builtins::SkillsStatusCommand.new(out: @out),
              "sync" => Builtins::SkillsSyncCommand.new,
            },
          ),
          "plan" => CommandGroup.new(
            path: ["plan"],
            desc: "Sync Cursor plans with GitHub issues",
            category: Command::Category::Workflow,
            children: {
              "new" => Builtins::PlanNewCommand.new,
              "link" => Builtins::PlanLinkCommand.new,
              "pull" => Builtins::PlanPullCommand.new,
              "push" => Builtins::PlanPushCommand.new,
              "status" => Builtins::PlanStatusCommand.new,
              "graph" => Builtins::PlanGraphCommand.new,
              "open" => Builtins::PlanOpenCommand.new,
              "split" => Builtins::PlanSplitCommand.new,
              "build" => Builtins::PlanBuildCommand.new,
              "build-node" => Builtins::PlanBuildNodeCommand.new,
              "drive" => Builtins::PlanDriveCommand.new,
              # Deprecated (plans#139): parses as it did, drives nothing, names `drive`; dropped next release.
              "build-driver" => Builtins::PlanBuildDriverCommand.new,
              "watch" => Builtins::PlanWatchCommand.new,
              "stop" => Builtins::PlanStopCommand.new,
              "hold" => Builtins::PlanHoldCommand.new,
              "resume" => Builtins::PlanResumeCommand.new,
              "rework" => Builtins::PlanReworkCommand.new,
              "apply-workflows" => Builtins::PlanApplyWorkflowsCommand.new,
              "init" => Builtins::PlanInitCommand.new,
              "hook-after-edit" => Builtins::PlanHookAfterEditCommand.new,
            },
          ),
          # The binary's version is the binary's, wherever it runs; the host
          # reads it inside a container to decide whether to provision there.
          "version" => Builtins::VersionCommand.new(out: @out),
        }.freeze
      end
    end
  end
end

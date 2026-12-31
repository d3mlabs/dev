# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_build_command"
require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan drive <ref> --record <id> [--dispatched] [--reach]
      # [--dry] [--jobs N] [--watch] [--model <id>] [--paused]
      # [--attended]`: the driver as its own process (dev#1161) — what
      # `dev plan build --local` and `dev plan open` start and watch, what
      # `dev plan build --watch` starts under `--dispatched` (dev#1213).
      # The one driver of the whole tree (plans#139): it starts every
      # leaf at any depth itself and never another driver. Plumbing, so
      # hidden from the listings: the flags are `build`'s, `--record` the
      # dispatch id its record is written under, `--dispatched` the nodes
      # sent to the pools instead of run here, `--paused` the record's
      # flag written before the first pass (dev#1225), `--attended` a
      # board sits over the driver, so it idles at a lull instead of
      # ending (dev#1232).
      class PlanDriveCommand < PlanVerbCommand
        extend T::Sig

        RECORD_FLAG = "--record"
        DISPATCHED_FLAG = "--dispatched"
        PAUSED_FLAG = "--paused"
        ATTENDED_FLAG = "--attended"
        REACH_FLAG = PlanBuildCommand::REACH_FLAG
        DRY_FLAG = PlanBuildCommand::DRY_FLAG
        JOBS_FLAG = PlanBuildCommand::JOBS_FLAG
        WATCH_FLAG = PlanBuildCommand::WATCH_FLAG
        MODEL_FLAG = PlanBuildCommand::MODEL_FLAG
        USAGE = T.let(
          "usage: dev plan drive <ref> #{RECORD_FLAG} <dispatch id> [#{DISPATCHED_FLAG}] [#{REACH_FLAG}] [#{DRY_FLAG}] " \
            "[#{JOBS_FLAG} N] [#{WATCH_FLAG}] [#{MODEL_FLAG} <id>] [#{PAUSED_FLAG}] [#{ATTENDED_FLAG}]".freeze,
          String,
        )

        sig { override.returns(String) }
        def desc
          "The driver `dev plan build --local` or `--watch` starts as its own process: the build's loop, over this machine's checkouts or the pools"
        end

        sig { override.returns(T::Boolean) }
        def hidden?
          true
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> #{RECORD_FLAG} <dispatch id> [#{DISPATCHED_FLAG}] [#{REACH_FLAG}] [#{DRY_FLAG}] [#{JOBS_FLAG} N] [#{WATCH_FLAG}] " \
            "[#{MODEL_FLAG} <id>] [#{PAUSED_FLAG}] [#{ATTENDED_FLAG}]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("ref", desc: "the plan, sub-plan or leaf the driver builds, as `build` took it")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(RECORD_FLAG, takes_value: true, desc: "the dispatch id the driver's record is written under"),
            Cli::Flag.new(DISPATCHED_FLAG, desc: "send the nodes to the pools, as `build --watch` does, instead of running them here"),
            Cli::Flag.new(REACH_FLAG, desc: "build the ref's reach: its subtree plus every node it waits on, across plans"),
            Cli::Flag.new(DRY_FLAG, desc: "derive and report every node, run nothing, lift nothing"),
            Cli::Flag.new(JOBS_FLAG, takes_value: true, desc: "cap how many node passes run at once"),
            Cli::Flag.new(WATCH_FLAG, desc: "the watcher said --watch; implied either way"),
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the agent model for every node built"),
            Cli::Flag.new(PAUSED_FLAG, desc: "start paused: derive and report every pass, dispatch nothing until the record's flag lifts"),
            Cli::Flag.new(ATTENDED_FLAG, desc: "a board sits over the driver: idle at a lull while a node is open, instead of ending"),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          record = args.value(RECORD_FLAG)
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref && record

          accessor.drive(
            ref,
            record: record,
            dispatched: args.flag?(DISPATCHED_FLAG),
            reach: args.flag?(REACH_FLAG),
            dry: args.flag?(DRY_FLAG),
            jobs: PlanBuildCommand.jobs_of(args),
            watch: args.flag?(WATCH_FLAG),
            model: args.value(MODEL_FLAG),
            paused: args.flag?(PAUSED_FLAG),
            attended: args.flag?(ATTENDED_FLAG),
          )
        end
      end
    end
  end
end

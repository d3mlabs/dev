# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan build <ref> [--reach] [--dry] [--local [--jobs N]]
      # [--watch] [--model <id>] [--json]`: the readiness-driven driver —
      # every node of the ref's subtree dispatched to its repo's plan
      # workflow (or, under `--local`, run through this machine's
      # checkouts) when its blockers are done or built, `--reach` following
      # the blockers into other plans; the hold and the `failed` mark on
      # the ref lifted first;
      # the stream on stdout under `--json`. `--subtree` and `--yes` are
      # retired (dev#1163): bare is the subtree, and nothing is asked.
      class PlanBuildCommand < PlanVerbCommand
        extend T::Sig

        REACH_FLAG = "--reach"
        DRY_FLAG = "--dry"
        LOCAL_FLAG = "--local"
        JOBS_FLAG = "--jobs"
        WATCH_FLAG = "--watch"
        MODEL_FLAG = "--model"
        JSON_FLAG = "--json"
        USAGE = T.let(
          "usage: dev plan build <ref> [#{REACH_FLAG}] [#{DRY_FLAG}] [#{LOCAL_FLAG} [#{JOBS_FLAG} N]] [#{WATCH_FLAG}] " \
            "[#{MODEL_FLAG} <id>] [#{JSON_FLAG}]".freeze,
          String,
        )
        # The selection flags of dev#1106, each refused naming what it became.
        RETIRED_FLAGS = T.let(
          {
            "--subtree" => "a bare `build` builds the ref's subtree; #{REACH_FLAG} follows its blockers into other plans",
            "--yes" => "nothing is asked; #{REACH_FLAG} builds into other plans without a question",
          }.freeze,
          T::Hash[String, String],
        )

        sig { override.returns(String) }
        def desc
          "Build a plan: run every node of its subtree whose blockers are done, as they become ready"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> [#{REACH_FLAG}] [#{DRY_FLAG}] [#{LOCAL_FLAG} [#{JOBS_FLAG} N]] [#{WATCH_FLAG}] [#{MODEL_FLAG} <id>] [#{JSON_FLAG}]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "ref", desc: "a plan, a sub-plan or a leaf, as n, #n, repo#n, owner/repo#n or URL; a bare n is this repo's",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(REACH_FLAG, desc: "build the ref's reach: its subtree plus every node it waits on, across plans, each plan entered named"),
            Cli::Flag.new(DRY_FLAG, desc: "derive and report every node, run nothing, lift nothing"),
            Cli::Flag.new(
              LOCAL_FLAG,
              desc: "run the nodes on this machine, in its checkouts, instead of dispatching each to its repo's plan workflow " \
                "(implies #{WATCH_FLAG}); the driver is its own process — `q` leaves it building, Ctrl-C stops it",
            ),
            Cli::Flag.new(
              JOBS_FLAG, takes_value: true,
              desc: "cap how many node passes run at once under #{LOCAL_FLAG}; without it every ready node runs, " \
                "or as many as this machine's `#{Dev::Settings::PLAN_JOBS_KEY}` setting allows",
            ),
            Cli::Flag.new(WATCH_FLAG, desc: "stay alive while something is left to run, reconciling as each node finishes; without it the driver dispatches what is ready and exits"),
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the agent model for every node built, over each node's own `Model:`"),
            Cli::Flag.new(JSON_FLAG, desc: "stream NDJSON events (schema #{Dev::Plan::BuildEvent::SCHEMA}) on stdout and nothing else there"),
          ]
        end

        sig { override.returns(T::Hash[String, String]) }
        def retired_flags
          RETIRED_FLAGS
        end

        class << self
          extend T::Sig

          # The one reading of `--jobs`, shared with the driver's own verb.
          #
          # @param args [Cli::ParsedArgs]
          # @return [Integer, nil] `--jobs`, a positive count; nil when absent —
          #   the setting, else the frontier, decides (dev#1153)
          # @raise [Dev::Plan::Accessor::UsageError] a value that is not one
          sig { params(args: Cli::ParsedArgs).returns(T.nilable(Integer)) }
          def jobs_of(args)
            value = args.value(JOBS_FLAG)
            return nil if value.nil?

            jobs = T.let(Integer(value, exception: false), T.nilable(Integer))
            raise Dev::Plan::Accessor::UsageError, "#{JOBS_FLAG} takes a positive count, not #{value.inspect}" if jobs.nil? || jobs < 1

            jobs
          end
        end

        private

        sig { override.returns(T::Boolean) }
        def draws?
          true
        end

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.build(
            ref,
            reach: args.flag?(REACH_FLAG),
            dry: args.flag?(DRY_FLAG),
            local: args.flag?(LOCAL_FLAG),
            jobs: self.class.jobs_of(args),
            watch: args.flag?(WATCH_FLAG),
            model: args.value(MODEL_FLAG),
            json: args.flag?(JSON_FLAG),
          )
        end
      end
    end
  end
end

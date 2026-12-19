# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/cli/fleet_host_reader"
require "dev/cli/fleet_host_verbs"
require "dev/fleet/applier"
require "dev/fleet/slot_service"
require "dev/runner_host"
require "dev/runner_registry"
require "dev/runner_user"
require "dev/slot_registration"
require "dev/ui"
require_relative "runner_grant_command"
require_relative "runner_plan_command"
require_relative "runner_register_command"
require_relative "runner_unregister_command"

module Dev
  module Cli
    module Builtins
      # `dev runner apply <archive>` — make this host what a fleet's plan
      # declares (plans#105): the diff `dev runner plan` prints, performed
      # one slot at a time (Dev::Fleet::Applier). Each slot the plan
      # drops or re-enrolls is drained first — GitHub's `busy` read until
      # it is false, for at most `--wait` seconds — then its service is
      # stopped and the verb acts: `register --dir <the same dir>` for a
      # slot kept, so its `_work` stays warm; `unregister` for one
      # dropped; `register --slots <n>` for a family nothing holds;
      # `grant`/`--revoke` for a group's selection. Every verb is
      # plans#95's own builtin, spelled as an operator would type it
      # (FleetHostVerbs). Last, every record of a family the plan declares
      # is stamped with the fleet and the generation — the one write an
      # apply of a plan the host already matches makes; `dev runner
      # status` prints it as `fleet: <owner/fleet>@<generation>`.
      #
      # A slot still busy when its wait runs out is left as it is and
      # named; the rest is applied and the exit is non-zero. There is no
      # `--force`: a job is never cancelled from here — re-run when it
      # finishes. A host the plan does not declare is refused, never
      # emptied. A leaf of the `runner` group.
      class RunnerApplyCommand < BuiltinCommand
        extend T::Sig

        # The archive positional was not given.
        class UnnamedArchiveError < ArgumentError; end

        # `--wait` is not a whole number of seconds.
        class MalformedWaitError < ArgumentError; end

        WAIT_FLAG = "--wait"

        # Builds the applier for one run: over the verbs bound to the run's
        # context, the reader the host is re-read through, and the runner
        # user the records are written as; injected so tests fake the verbs,
        # the service and the drain.
        ApplierFactory = T.type_alias do
          T.proc.params(
            context: ExecutionContext,
            enrolled: Dev::Fleet::Enrolled::Reader,
            runner_user: T.nilable(Dev::RunnerUser),
            wait: Integer,
          ).returns(Dev::Fleet::Applier)
        end

        # @param reader [FleetHostReader] reads the plan and the host, and diffs them
        # @param applier_factory [ApplierFactory]
        sig { params(reader: FleetHostReader, applier_factory: ApplierFactory).void }
        def initialize(reader: FleetHostReader.new, applier_factory: self.class.applier_factory)
          super()
          @reader = reader
          @applier_factory = applier_factory
        end

        class << self
          extend T::Sig

          # The production applier: plans#95's builtins over the given host
          # seams (the same the `runner` group's own `register`,
          # `unregister` and `grant` are built with), the slots' service,
          # GitHub, and the record writer as the runner user.
          #
          # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule's user
          # @param runner_host_factory [RunnerRegisterCommand::RunnerHostFactory] `dev runner up`'s implementation, register's first step
          # @return [ApplierFactory]
          sig do
            params(runner_user_factory: Dev::RunnerHost::RunnerUserFactory, runner_host_factory: RunnerRegisterCommand::RunnerHostFactory)
              .returns(ApplierFactory)
          end
          def applier_factory(runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) },
            runner_host_factory: ->(ui) { Dev::RunnerHost.new(ui: ui, runner_user_factory: runner_user_factory) })
            lambda do |context, enrolled, runner_user, wait|
              Dev::Fleet::Applier.new(
                verbs: FleetHostVerbs.new(
                  context: context,
                  register_factory: ->(role_resolver) { RunnerRegisterCommand.new(runner_host_factory:, runner_user_factory:, role_resolver:) },
                  unregister: RunnerUnregisterCommand.new(runner_user_factory:),
                  grant: RunnerGrantCommand.new(runner_user_factory:),
                ),
                service: Dev::Fleet::SlotService.new,
                registry: Dev::RunnerRegistry.new,
                enrolled: enrolled,
                writer: Dev::SlotRegistration::Writer.new(as_user: runner_user&.name),
                wait: wait,
              )
            end
          end
        end

        sig { override.returns(String) }
        def desc
          <<~DESC
            Make this host what a fleet's plan declares, one slot at a time

            Reads the plan from the fleet's release archive (or its stage, or the
            plan.yml), prints the diff `dev runner plan` prints, then performs it. A
            slot the plan drops or re-enrolls is drained first — GitHub's busy flag
            read until it clears, for at most #{WAIT_FLAG} seconds — then its service is
            stopped and the verb runs: `dev runner register --dir <the same dir>` for
            a slot kept, so its _work stays warm; `dev runner unregister` for one
            dropped; `dev runner register --slots <n>` for a family nothing here holds;
            `dev runner grant` (and --revoke) for a group's selection. Each is the
            builtin as typed by hand, refusals included. Then every record of a family
            the plan declares is stamped with the fleet and the generation — the one
            write an apply of a plan this host already matches makes.

            A slot still busy when its wait runs out is left as it was and named; the
            rest of the plan is applied and the exit is non-zero. There is no --force:
            a job is never cancelled from here — re-run when it finishes. A host the
            plan does not declare is refused, never emptied: add it to the pools
            file's hosts: block. A plan of a schema this dev does not read names
            `dev up`.
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<archive> [#{WAIT_FLAG} <seconds>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("archive", desc: "the fleet's release archive (`dev release` ships it), its stage (`dev build fleet` fills it), or a plan.yml")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(WAIT_FLAG, takes_value: true,
              desc: "seconds a busy slot is given to finish its job before it is left as it is; default: #{Dev::Fleet::Applier::DEFAULT_WAIT}"),
          ]
        end

        # @raise [UnnamedArchiveError]
        # @raise [MalformedWaitError]
        # @raise [Dev::Fleet::PlanArchive::NoPlanError]
        # @raise [Dev::Fleet::Plan::UnknownSchemaError] a plan a newer dev wrote
        # @raise [Dev::Fleet::Applier::UndeclaredHostError] the plan does not declare this host
        # @raise [Dev::Fleet::Applier::SlotsBusyError] a slot stayed busy; everything else applied
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          archive = args.positionals.first
          raise UnnamedArchiveError, "dev runner apply takes the fleet's archive: `dev runner apply <archive>`" unless archive

          wait = wait_seconds(args)
          reading = @reader.read(Pathname.new(archive).expand_path, ui: context.ui)
          RunnerPlanCommand.print(reading.diff, ui: context.ui)
          applier = @applier_factory.call(context, reading.enrolled, reading.runner_user, wait)
          applier.apply!(plan: reading.plan, diff: reading.diff, ui: context.ui)
        end

        private

        # @param args [Cli::ParsedArgs]
        # @return [Integer] `--wait`'s seconds, or the default
        # @raise [MalformedWaitError]
        sig { params(args: Cli::ParsedArgs).returns(Integer) }
        def wait_seconds(args)
          value = args.value(WAIT_FLAG)
          return Dev::Fleet::Applier::DEFAULT_WAIT if value.nil?
          raise MalformedWaitError, "#{WAIT_FLAG} takes whole seconds, got #{value.inspect}" unless value.match?(/\A\d+\z/)

          Integer(value, 10)
        end
      end
    end
  end
end

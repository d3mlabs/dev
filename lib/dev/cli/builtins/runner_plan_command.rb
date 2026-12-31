# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/cli/fleet_host_reader"
require "dev/fleet/diff"
require "dev/ui"

module Dev
  module Cli
    module Builtins
      # `dev runner plan <archive>` — the diff between a fleet's plan and
      # this host's enrollments, printed and nothing else (plans#105): the
      # families to enroll, to amend in place and to retire, slot by
      # ordinal; the runner groups this host's families sit in, as GitHub
      # records them against the plan (the deployer's to converge); the
      # families already as declared. What `dev runner apply <archive>`
      # would do, read the same way (Dev::Fleet::Diff over
      # Dev::Fleet::Enrolled), so the operator sees the transitions before
      # any slot drains. The argument is the fleet's release archive as
      # `dev release` ships it, the stage `dev build fleet` fills, or its
      # `plan.yml`. A host the plan does not declare is said as such: the
      # fleet does not know it. A family of another owner's enrolled here
      # (dev#1207) is named once as that owner's and touched by nothing.
      # A leaf of the `runner` group.
      class RunnerPlanCommand < BuiltinCommand
        extend T::Sig

        # The archive positional was not given.
        class UnnamedArchiveError < ArgumentError; end

        # What leads another owner's family in the frame: no verdict —
        # the line is not a transition, and not this fleet's to judge.
        ANOTHER_OWNERS_GLYPH = "·"

        # @param reader [FleetHostReader] reads the plan and the host, and diffs them
        sig { params(reader: FleetHostReader).void }
        def initialize(reader: FleetHostReader.new)
          super()
          @reader = reader
        end

        sig { override.returns(String) }
        def desc
          <<~DESC
            Print what a fleet's plan would change on this host — nothing is written

            The plan is read from the fleet's release archive (or its stage, or the
            plan.yml) and held against this host's enrollments and GitHub's record of
            them: one line per family to enroll, to amend in place (which slots are
            kept, added or dropped, and what moved under them — the role's version,
            its labels, its confinement) or to retire, one per runner group this host's
            families sit in — as declared, or how GitHub's record differs, which is the
            deployer's to converge (`dev deploy runners`) — and the families already as
            declared.
            A record carrying another generation, or none, is an amend too: `dev runner
            apply` stamps every record with the fleet and the generation. The plan speaks
            for the fleet's families alone — those scoped to its owner, or stamped by it;
            a family of another owner's enrolled here is named as that owner's and left
            alone. A host the plan does not declare reads as such; `apply` refuses it
            rather than empty it.
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<archive>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("archive", desc: "the fleet's release archive (`dev release` ships it), its stage (`dev build fleet` fills it), or a plan.yml")]
        end

        # @raise [UnnamedArchiveError]
        # @raise [Dev::Fleet::PlanArchive::NoPlanError]
        # @raise [Dev::Fleet::Plan::UnknownSchemaError] a plan a newer dev wrote
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          archive = args.positionals.first
          raise UnnamedArchiveError, "dev runner plan takes the fleet's archive: `dev runner plan <archive>`" unless archive

          reading = @reader.read(Pathname.new(archive).expand_path, ui: context.ui)
          self.class.print(reading.diff, ui: context.ui)
        end

        class << self
          extend T::Sig

          # The diff as both verbs print it: `plan` as its whole output,
          # `apply` before it acts.
          #
          # @param diff [Dev::Fleet::Diff]
          # @param ui [Ui]
          sig { params(diff: Dev::Fleet::Diff, ui: Ui).void }
          def print(diff, ui:)
            ui.frame("#{diff.generation} on #{diff.host}") do
              unless diff.host_declared?
                ui.note("{{?}} #{diff.host} is in no `hosts:` of #{diff.generation}'s plan — the fleet does not know this host; nothing to apply here")
                next
              end

              management = diff.management
              ui.note("#{MANAGEMENT_GLYPHS.fetch(management.state)} #{management}") if management
              diff.enrolls.each { |change| ui.note("{{v}} #{change}") }
              diff.amends.each { |change| ui.note("{{!}} #{change}") }
              diff.retires.each { |change| ui.note("{{x}} #{change}") }
              diff.groups.each { |state| ui.note("#{state.as_declared? ? "{{v}}" : "{{x}}"} #{state}") }
              diff.unchanged.each { |id| ui.note("{{v}} #{id} as declared") }
              diff.another_owners.each { |family| ui.note("#{ANOTHER_OWNERS_GLYPH} #{family}") }
              ui.note("{{v}} nothing to apply — #{diff.host} is as #{diff.generation} declares it") if diff.empty?
            end
          end
        end

        # The glyph each state of the management slot's line opens with.
        MANAGEMENT_GLYPHS = T.let(
          {
            Dev::Fleet::Diff::ManagementSlot::State::Enrolled => "{{v}}",
            Dev::Fleet::Diff::ManagementSlot::State::Absent => "{{x}}",
            Dev::Fleet::Diff::ManagementSlot::State::Behind => "{{!}}",
          }.freeze,
          T::Hash[Dev::Fleet::Diff::ManagementSlot::State, String],
        )
      end
    end
  end
end

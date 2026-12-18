# typed: strict
# frozen_string_literal: true

require "stringio"

require "dev/cli/command"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_host"
require "dev/runner_teardown"
require "dev/runner_user"
require "dev/ui"

module Dev
  module Cli
    module Builtins
      # `dev runner unregister [<id>|<dir>] [--yes]` — the exit of the
      # enrollment lifecycle register enters and status inspects: remove
      # this host's runner enrollments under a family id (service, GitHub
      # registration, enrollment files and each slot's `_work` tree, said
      # with its size before it goes; binaries stay — see
      # Dev::RunnerTeardown). A slot to re-enroll warm is `register --dir
      # <its dir>`, not this.
      #
      #   dev runner unregister d3mlabs:ai-flow:agent      # one family: its three slots, the orchestrator's untouched
      #   dev runner unregister d3mlabs:ai-flow:agent:2    # one slot
      #   dev runner unregister d3mlabs                    # leave the org: every family there
      #   dev runner unregister ~/actions-runner-2         # by dir — a dir nothing names
      #   dev runner unregister                            # lists this host's ids by scope and asks which
      #
      # The id is the frame's title in `dev runner status`
      # (`d3mlabs:ai-flow:agent · slots: 3`): `<scope>[:<group>]:<role>[:<n>]`,
      # each `:` narrowing one level, every prefix the set below it
      # (RunnerFamily::Id). A dir's name is history and says nothing
      # reliable about its family, so the bare form lists every slot
      # under its id before asking. Destructive, so it asks — naming id,
      # runner, dir and whether a service is installed, once for several
      # slots — unless `--yes`, which needs the enrollment named: a bare
      # yes has nothing to be sure of. Enrollments are resolved by
      # discovery alone (every `actions-runner*/.runner` under the
      # operator's home and, under the Linux host rule, the runner user's;
      # never gh), so the host whose slots all live under `/home/runner`
      # sees them here as `status` does. A leaf of the `runner` group.
      class RunnerUnregisterCommand < BuiltinCommand
        extend T::Sig

        # The bare form was run where nothing is enrolled: there is nothing
        # to list, nothing to ask. A RuntimeError so the CLI boundary prints
        # it and exits 1.
        class NothingEnrolledError < RuntimeError; end

        # The bare form could not be asked which enrollment — `--yes` with
        # no argument, or no terminal to pick at — so nothing changed: the
        # message names the ids to pick from.
        class UnnamedEnrollmentError < RuntimeError; end

        YES_FLAG = "--yes"

        # @param teardown [Dev::RunnerTeardown] resolves and removes enrollments
        # @param discovery [Dev::RunnerDiscovery] this host's enrollments under the operator's home
        # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule's user, whose home the scan also covers; nil off Linux
        # @param out [IO, StringIO]
        sig do
          params(
            teardown: Dev::RunnerTeardown,
            discovery: Dev::RunnerDiscovery,
            runner_user_factory: Dev::RunnerHost::RunnerUserFactory,
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(teardown: Dev::RunnerTeardown.new, discovery: Dev::RunnerDiscovery.new,
                       runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) }, out: $stdout)
          super()
          @teardown = teardown
          @discovery = discovery
          @runner_user_factory = runner_user_factory
          @out = out
        end

        sig { override.returns(String) }
        def desc
          "Remove this host's runner enrollments under a family id — one family, one slot, or everything at a scope — each slot's _work tree with it"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        # The enrollment is named one of two ways, or picked from the list
        # the bare form shows.
        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<id>|<dir>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "id", optional: true,
              desc: "a family id — the frame's title in `dev runner status`, `<scope>[:<group>]:<role>[:<n>]` " \
                "(#{Dev::RunnerFamily::Id::EXAMPLE} is the family, #{Dev::RunnerFamily::Id::EXAMPLE}:2 one slot, d3mlabs:ai-flow or d3mlabs " \
                "everything under it)",
            ),
            Cli::Positional.new("dir", optional: true, desc: "a runner directory, e.g. ~/actions-runner-2: that one slot, for a dir no id names"),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [Cli::Flag.new(YES_FLAG, desc: "skip the confirmation; needs the enrollment named. What each slot's _work held and its size is still said as it goes")]
        end

        # What the id argument can be, from discovery alone (offline; never
        # gh): every id and prefix this host's slots answer to, in
        # discovery order — each slot's scope, group, family and the slot
        # itself, once — so typing an org narrows to its groups, a group
        # to its roles, a role to its slots. Nothing once an enrollment is
        # named; flags never count as one.
        sig { override.params(words: T::Array[String]).returns(T::Array[String]) }
        def completions(words)
          return [] if words.any? { |word| !word.start_with?("--") }

          references(discovery_for(Dev::NoUi.new(out: $stderr)).ids)
        end

        # Resolve the reference — the argument, or the bare form's pick —
        # ask once through the context's Ui (no terminal is a no; `--yes`
        # answers for it), tear down every slot resolved — family by
        # family, slot order within, so a refusal partway leaves the lower
        # slots gone and the rest named by the error.
        #
        # @raise [NothingEnrolledError] the bare form on a host with no enrollments
        # @raise [UnnamedEnrollmentError] the bare form with `--yes`, or with no terminal to pick at
        # @raise [Dev::RunnerFamily::Id::MalformedIdError] a reference that is neither a dir nor an id
        # @raise [Dev::RunnerDiscovery::AmbiguousEnrollmentError] a slot id two dirs answer to
        # @raise [Dev::RunnerDiscovery::NoSuchEnrollmentError] nothing matches
        # @raise [Dev::RunnerTeardown::TeardownFailedError] a step was refused
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          discovery = discovery_for(context.ui)
          reference = args.positionals.first || pick(discovery, yes: args.flag?(YES_FLAG), ui: context.ui)
          enrollments = discovery.resolve(reference)
          unless args.flag?(YES_FLAG) || context.ui.confirm(question(reference, enrollments, discovery))
            @out.puts "dev: nothing changed."
            return
          end

          enrollments.each { |enrollment| @teardown.teardown!(enrollment, ui: context.ui) }
        end

        private

        # This host's enrollments wherever the rule puts them: the
        # operator's home, and the runner user's under the Linux host
        # rule — the scan `status` and `register` make, so a host whose
        # slots all belong to the runner user is not read as empty here.
        #
        # @param ui [Ui] the host rule's user speaks through it (it never does, for a home)
        # @return [Dev::RunnerDiscovery]
        sig { params(ui: Ui).returns(Dev::RunnerDiscovery) }
        def discovery_for(ui)
          runner_user = @runner_user_factory.call(ui)
          runner_user ? @discovery.also_under(runner_user.home) : @discovery
        end

        # The bare form: every slot on this host listed under its family
        # id, families under their scope, then one picked from the same
        # candidates Tab completes. `--yes` is refused first — before
        # anything is listed or asked — since a yes to a question never
        # put names nothing.
        #
        # @param discovery [Dev::RunnerDiscovery] this host's enrollments
        # @param yes [Boolean] `--yes`
        # @param ui [Ui] asks; no terminal is a refusal
        # @return [String] an id
        # @raise [NothingEnrolledError] when the host has no enrollments
        # @raise [UnnamedEnrollmentError] with `--yes`, or when nobody can pick
        sig { params(discovery: Dev::RunnerDiscovery, yes: T::Boolean, ui: Ui).returns(String) }
        def pick(discovery, yes:, ui:)
          ids = discovery.ids
          raise NothingEnrolledError, "no runner is enrolled on this host — nothing to unregister" if ids.empty?

          by_family = ids.group_by { |_enrollment, id| id.family }
          raise UnnamedEnrollmentError, unnamed("#{YES_FLAG} with no enrollment named", by_family) if yes

          @out.puts "This host's enrollments:"
          by_family.group_by { |family, _slots| family.scope }.each do |scope, families|
            @out.puts "  #{scope}"
            families.each do |family, slots|
              @out.puts "    #{family} — #{plural(slots.length, "slot")}"
              slots.each { |enrollment, id| @out.puts "      #{id}  #{enrollment.name} (#{describe(enrollment)})" }
            end
          end
          picked = ui.choose("Unregister which id?", references(ids))
          picked || raise(UnnamedEnrollmentError, unnamed("no terminal to ask at", by_family))
        end

        # The refusal's message: why, the two forms of the argument, and
        # the family ids this host holds so the next run can name one.
        #
        # @param why [String]
        # @param by_family [Hash{Dev::RunnerFamily::Id => Array}] the slots by family id
        # @return [String]
        sig { params(why: String, by_family: T::Hash[Dev::RunnerFamily::Id, T::Array[[Dev::RunnerDiscovery::Enrollment, Dev::RunnerFamily::Id]]]).returns(String) }
        def unnamed(why, by_family)
          holds = by_family.map { |family, slots| "#{family}: #{plural(slots.length, "slot")}" }.join(", ")
          "nothing changed: #{why} — name the enrollment: `dev runner unregister <id>` or `<dir>` (this host holds #{holds})"
        end

        # Every way the enrollments can be named: each slot id's prefixes
        # — scope, group, family — then the slot, each once, in discovery
        # order — the completion list and the bare form's options alike.
        #
        # @param ids [Hash{Dev::RunnerDiscovery::Enrollment => Dev::RunnerFamily::Id}]
        # @return [Array<String>]
        sig { params(ids: T::Hash[Dev::RunnerDiscovery::Enrollment, Dev::RunnerFamily::Id]).returns(T::Array[String]) }
        def references(ids)
          ids.values.flat_map(&:prefixes).uniq.map(&:to_s)
        end

        # One question for everything resolved: a lone slot named in full
        # by its id; several listed one by one under what they matched,
        # then asked about as a whole.
        #
        # @param reference [String] what the operator named
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] family by family, never empty
        # @param discovery [Dev::RunnerDiscovery] names each slot
        # @return [String] the question, without the [y/N] cue
        sig { params(reference: String, enrollments: T::Array[Dev::RunnerDiscovery::Enrollment], discovery: Dev::RunnerDiscovery).returns(String) }
        def question(reference, enrollments, discovery)
          first = T.must(enrollments.first)
          return "Unregister #{discovery.id_of(first)} — #{first.name} (#{describe(first)})?" if enrollments.length == 1

          @out.puts "#{enrollments.length} slots on this host match #{reference}:"
          enrollments.each { |enrollment| @out.puts "  #{discovery.id_of(enrollment)}  #{enrollment.name} (#{describe(enrollment)})" }
          "Unregister all #{enrollments.length}?"
        end

        # @param enrollment [Dev::RunnerDiscovery::Enrollment]
        # @return [String] its dir and whether a service is installed
        sig { params(enrollment: Dev::RunnerDiscovery::Enrollment).returns(String) }
        def describe(enrollment)
          "#{enrollment.display_dir}, #{enrollment.service_installed ? "service installed" : "no service"}"
        end

        # @param count [Integer]
        # @param noun [String]
        # @return [String] "1 slot", "3 slots"
        sig { params(count: Integer, noun: String).returns(String) }
        def plural(count, noun)
          "#{count} #{noun}#{"s" unless count == 1}"
        end
      end
    end
  end
end

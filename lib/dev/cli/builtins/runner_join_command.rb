# typed: strict
# frozen_string_literal: true

require "etc"
require "dev/cli/command"
require "dev/enrolled_runner"
require "dev/fleet/host_name"
require "dev/fleet/host_record"
require "dev/fleet/management"
require "dev/fleet/service_context"
require "dev/host_probe_guard"
require "dev/job_gh_token"
require "dev/operator_access"
require "dev/operator_edge"
require "dev/platform"
require "dev/runner_discovery"
require "dev/runner_host"
require "dev/runner_registry"
require "dev/runner_setup"
require "dev/runner_setup_config"
require "dev/runner_user"
require "dev/slot_registration"
require "dev/version"

module Dev
  module Cli
    module Builtins
      # `dev runner join <owner/fleet> --as <name> [--replace]`: make this
      # host a member of a fleet (dev#1208) by enrolling the fleet's
      # **management slot** here — `<owner/fleet>:fleet:1`, labels `fleet`
      # and `host-<name>`, at the fleet repo, its service running as the
      # operator — the hands the fleet's deploy lands `dev runner apply`
      # through. `--as` is the name the fleet knows the host by: the key
      # its share of every plan sits under (`hosts:`), a GitHub label
      # (Fleet::HostName), and it is required — a host is named by its
      # fleet, never by its hostname.
      #
      # The order of work: the operator's login is probed at the fleet
      # repo; the name is checked against the fleet repo's runners — one
      # carrying `host-<name>` under another registration than this
      # host's own is refused (HostNameHeldError), `--replace` takes it
      # over; the slot is enrolled (RunnerSetup, `svc.sh install
      # <operator>` on Linux); a Mac's slot gets the jobs' gh credential
      # (JobGhToken: the keychain is unreadable from the LaunchAgent) and
      # a Linux host the operator's sudoers edge (OperatorEdge: `apply`'s
      # `register` runs `dev runner up`'s root steps from a service); the
      # job's session is tried — `dev --version` and `gh auth status` as
      # the service runs them (Fleet::ServiceContext) — and join does not
      # finish when either fails; then the slot's record
      # (SlotRegistration, management shape) and the host's fleet record
      # (Fleet::HostRecord: the name, the registration id read back from
      # the dir, the time). Re-run, it re-joins in place; `dev runner
      # unregister <owner/fleet>:fleet:1` leaves the fleet. Joining two
      # fleets is two joins: two slots, two records. The operator's view
      # is docs/runners.md.
      class RunnerJoinCommand < BuiltinCommand
        extend T::Sig

        # The fleet positional was not given.
        class UnnamedFleetError < ArgumentError; end

        # `--as` was not given: the fleet names its hosts.
        class UnnamedHostError < ArgumentError; end

        # Another registration at the fleet repo carries `host-<name>`:
        # the name is another host's (or a lost registration of this one)
        # and `--replace` was not given. A RuntimeError so the CLI
        # boundary prints it and exits 1.
        class HostNameHeldError < RuntimeError; end

        # The slot enrolled but the dir records no registration id to
        # write into the host's fleet record.
        class RegistrationUnreadError < RuntimeError; end

        AS_FLAG = "--as"
        REPLACE_FLAG = "--replace"

        # The management slot's dir under the operator's home, per fleet.
        DIR_PREFIX = T.let("#{Dev::RunnerDiscovery::DIR_STEM}-#{Dev::RunnerRole::MANAGEMENT_NAME}-".freeze, String)

        # Builds the setup that enrolls the slot: the config, the fleet repo,
        # the user the service runs as (nil for svc.sh's own choice), the
        # host's name and the Ui.
        RunnerSetupFactory = T.type_alias do
          T.proc.params(config: RunnerSetupConfig, fleet: String, service_user: T.nilable(String), host_name: String, ui: Ui).returns(Dev::RunnerSetup)
        end

        # Builds the job session's check for a slot dir.
        ServiceContextFactory = T.type_alias { T.proc.params(runner_dir: String).returns(Dev::Fleet::ServiceContext) }

        # Builds the operator's edge over the host rule's user (Linux).
        OperatorEdgeFactory = T.type_alias { T.proc.params(runner_user: Dev::RunnerUser).returns(Dev::OperatorEdge) }

        # Builds the jobs' gh credential step (a Mac).
        JobTokenFactory = T.type_alias { T.proc.params(ui: Ui).returns(Dev::JobGhToken) }

        # @param registry [#find, #carrying, #remove!] the GitHub boundary; T.untyped so tests fake it
        # @param refresher [Proc] how the operator's login is widened when the pre-flight offers it
        # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule's user; nil off Linux
        # @param runner_setup_factory [RunnerSetupFactory]
        # @param discovery [Dev::RunnerDiscovery] this host's enrollments under the operator's home, where the slot lives
        # @param host_records [Dev::Fleet::HostRecord::Store] where the host's fleet records are kept
        # @param registration_writer [Dev::SlotRegistration::Writer] writes the slot's record, as the operator
        # @param service_context_factory [ServiceContextFactory]
        # @param operator_edge_factory [OperatorEdgeFactory]
        # @param job_token_factory [JobTokenFactory]
        # @param operator [String] the user running join, whose service the slot is
        # @param home [String] the operator's home
        # @param host_os [String] "darwin" / "linux"; by default this machine's (a host probe — refused
        #   under the test harness, HostProbeGuard)
        # @param clock [Proc] now, for the record's time
        sig do
          params(
            registry: T.untyped,
            refresher: Dev::OperatorAccess::Refresher,
            runner_user_factory: Dev::RunnerHost::RunnerUserFactory,
            runner_setup_factory: RunnerSetupFactory,
            discovery: Dev::RunnerDiscovery,
            host_records: Dev::Fleet::HostRecord::Store,
            registration_writer: Dev::SlotRegistration::Writer,
            service_context_factory: T.nilable(ServiceContextFactory),
            operator_edge_factory: OperatorEdgeFactory,
            job_token_factory: JobTokenFactory,
            operator: String,
            home: String,
            host_os: T.nilable(String),
            clock: T.proc.returns(Time),
          ).void
        end
        def initialize(
          registry: Dev::RunnerRegistry.new,
          refresher: Dev::OperatorAccess::DEFAULT_REFRESHER,
          runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) },
          runner_setup_factory: ->(config, fleet, service_user, host_name, ui) {
            Dev::RunnerSetup.new(config:, repo: fleet, org: false, service_user:, host_name:, ui:)
          },
          discovery: Dev::RunnerDiscovery.new,
          host_records: Dev::Fleet::HostRecord::Store.new,
          registration_writer: Dev::SlotRegistration::Writer.new,
          service_context_factory: nil,
          operator_edge_factory: ->(runner_user) {
            Dev::OperatorEdge.new(operator: runner_user.operator, runner_user: runner_user.name, homes: [Dir.home, runner_user.home])
          },
          job_token_factory: ->(ui) { Dev::JobGhToken.new(ui: ui) },
          operator: T.must(Etc.getpwuid(Process.uid)).name,
          home: Dir.home,
          host_os: nil,
          clock: -> { Time.now }
        )
          super()
          @registry = registry
          @operator_access = T.let(Dev::OperatorAccess.new(registry: registry, refresher: refresher), Dev::OperatorAccess)
          @runner_user_factory = runner_user_factory
          @runner_setup_factory = runner_setup_factory
          @discovery = discovery
          @host_records = host_records
          @registration_writer = registration_writer
          @operator_edge_factory = operator_edge_factory
          @job_token_factory = job_token_factory
          @operator = operator
          @home = home
          # Read at the call, not here: the composition root builds every
          # builtin, and the probe is the verb's alone.
          @host_os = host_os
          @service_context_factory = T.let(
            service_context_factory || ->(runner_dir) {
              Dev::Fleet::ServiceContext.new(runner_dir: runner_dir, operator: @operator, home: @home, host_os: resolved_host_os)
            },
            ServiceContextFactory,
          )
          @clock = clock
        end

        sig { override.returns(String) }
        def desc
          <<~DESC
            Join a fleet: enroll its management slot on this host, named by the fleet

              dev runner join d3mlabs/fleet --as jpd-mbp

            The management slot is the one runner per fleet a host carries at the
            fleet's repo — <owner/fleet>:fleet:1, labels `fleet` and `host-<name>` —
            through which the fleet's deploy lands `dev runner apply` here. Its service
            runs as you, the operator: the identity that converges the host. #{AS_FLAG} is
            the name the fleet knows this host by, the key its share of every plan sits
            under (the pools file's hosts:), a GitHub label (letters, digits, -, _, .);
            it is required. `dev runner plan`, `apply` and `status` name the host by it
            from then on, and `register` names the slots it enrolls from it.

            A host-<name> another registration at the fleet carries is refused, naming
            it; #{REPLACE_FLAG} takes the name over. On a Mac the slot's jobs get a gh credential
            (the keychain login is unreadable from the LaunchAgent); on Linux the unit
            runs as you and you gain a sudoers edge on dev's own root steps, so the
            deploy's `apply` can run `dev runner up`'s work from a service. Then the
            job's session is tried — `dev --version` and `gh auth status` as the service
            runs them — and join does not finish while either fails. The host keeps a
            record per fleet (name, registration id, time); `dev runner unregister
            <owner/fleet>:fleet:1` leaves the fleet, and `status` names the fleet left.
            Two fleets on one host are two joins.
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<owner/fleet> #{AS_FLAG} <name> [#{REPLACE_FLAG}]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("fleet", desc: "the fleet repo, owner/repo, where the management slot enrolls")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(AS_FLAG, takes_value: true,
              desc: "the name the fleet knows this host by — the key of its hosts: entry, a GitHub label; required"),
            Cli::Flag.new(REPLACE_FLAG, desc: "take host-<name> over from another registration at the fleet that carries it"),
          ]
        end

        # @raise [UnnamedFleetError]
        # @raise [Dev::EnrolledRunner::MalformedRepoError] the positional is not an owner/repo
        # @raise [UnnamedHostError]
        # @raise [Dev::Fleet::HostName::NotALabelError] the name is no GitHub label
        # @raise [Dev::OperatorAccess::RefusedError] the login cannot read the fleet's runners
        # @raise [HostNameHeldError]
        # @raise [Dev::RunnerSetup::Error] the enrollment failed
        # @raise [Dev::Fleet::ServiceContext::ServiceContextError] the job's session cannot run dev or gh
        # @raise [RegistrationUnreadError]
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          fleet = args.positionals.first
          raise UnnamedFleetError, "dev runner join takes the fleet repo: `dev runner join <owner/fleet> #{AS_FLAG} <name>`" unless fleet

          fleet = Dev::EnrolledRunner.for(fleet).scope
          named = args.value(AS_FLAG)
          raise UnnamedHostError, "dev runner join names the host for the fleet: pass `#{AS_FLAG} <name>` (a GitHub label, e.g. #{AS_FLAG} jpd-mbp)" unless named

          host_name = Dev::Fleet::HostName.new(named)
          management = Dev::Fleet::Management.new(fleet: fleet)
          ui = context.ui
          @operator_access.check_join!(fleet: fleet, ui: ui)

          own = own_slot(management)
          claim_name!(fleet, host_name, own, replace: args.flag?(REPLACE_FLAG), ui: ui)

          runner_user = @runner_user_factory.call(ui)
          role = management.role(host_name)
          config = RunnerSetupConfig.new(
            role: role, dir: own&.dir || File.join(@home, "#{DIR_PREFIX}#{fleet.tr("/", "-")}"),
            name: role.slot_base(host_name.to_s), replace: args.flag?(REPLACE_FLAG),
          )
          setup = @runner_setup_factory.call(config, fleet, runner_user&.operator, host_name.to_s, ui)
          setup.run
          dir = setup.resolve_dir

          if runner_user
            @operator_edge_factory.call(runner_user).ensure!(ui: ui)
          else
            @job_token_factory.call(ui).ensure!(runner_dir: dir)
          end
          @service_context_factory.call(dir).check!

          @registration_writer.write!(registration(fleet), runner_dir: dir)
          enrollment = @discovery.at(dir)
          raise RegistrationUnreadError, "#{dir} records no registration after the enrollment — nothing to write into the host's fleet record" unless enrollment

          record = Dev::Fleet::HostRecord.new(fleet: fleet, name: host_name, registration_id: enrollment.agent_id, joined_at: @clock.call)
          @host_records.write!(record)
          ui.note("{{v}} #{host_name} joined #{fleet}: #{management.slot_id} (#{enrollment.name}, registration #{enrollment.agent_id}) " \
            "runs as #{@operator} — the fleet's deploy applies its plan here")
        end

        private

        # This machine's OS, as given or probed once at the call.
        #
        # @return [String]
        sig { returns(String) }
        def resolved_host_os
          @host_os ||= HostProbeGuard.probe("Platform.os", inject: "host_os:") { Platform.os }
        end

        # This host's enrollment of the fleet's management slot, if any:
        # the dir under the operator's home whose record answers to the
        # family's id.
        #
        # @param management [Dev::Fleet::Management]
        # @return [Dev::RunnerDiscovery::Enrollment, nil]
        sig { params(management: Dev::Fleet::Management).returns(T.nilable(Dev::RunnerDiscovery::Enrollment)) }
        def own_slot(management)
          @discovery.ids.find { |_enrollment, id| id.family == management.id }&.first
        end

        # The name's claim: every runner at the fleet carrying
        # `host-<name>` under a registration that is not this host's own
        # is refused, or — `--replace` — removed server-side so the name
        # is this host's alone. GitHub's runner record has no last-seen
        # time, so the holder is named by its name, id, status and labels.
        #
        # @param fleet [String]
        # @param host_name [Dev::Fleet::HostName]
        # @param own [Dev::RunnerDiscovery::Enrollment, nil] this host's own slot
        # @param replace [Boolean]
        # @param ui [Ui]
        # @return [void]
        # @raise [HostNameHeldError]
        sig { params(fleet: String, host_name: Dev::Fleet::HostName, own: T.nilable(Dev::RunnerDiscovery::Enrollment), replace: T::Boolean, ui: Ui).void }
        def claim_name!(fleet, host_name, own, replace:, ui:)
          holders = @registry.carrying(scope: fleet, label: host_name.label).reject { |runner| own && runner.id == own.agent_id }
          return if holders.empty?

          described = holders.map { |runner| "'#{runner.name}' (id #{runner.id}, #{runner.status}, labels #{runner.custom_labels.join(",")})" }
          unless replace
            raise HostNameHeldError,
              "#{host_name.label} at #{fleet} is carried by #{described.join(", ")} — another host's registration, or one this host lost; " \
              "pass #{REPLACE_FLAG} to take #{host_name} over"
          end

          holders.each do |runner|
            ui.note("{{!}} #{REPLACE_FLAG}: removing '#{runner.name}' (id #{runner.id}) at #{fleet}, which carried #{host_name.label}")
            @registry.remove!(scope: fleet, runner_id: runner.id)
          end
        end

        # The slot's record: the management shape — the fleet's role,
        # declared nowhere, held by the fleet at no generation (the
        # deploy's apply never stamps it).
        #
        # @param fleet [String]
        # @return [Dev::SlotRegistration]
        sig { params(fleet: String).returns(Dev::SlotRegistration) }
        def registration(fleet)
          Dev::SlotRegistration.new(
            checkout: nil, repo: fleet, org: false, role: Dev::RunnerRole::MANAGEMENT_NAME, repo_given: false,
            confined_as: nil, dev_version: Dev::Version.current, fleet: fleet,
          )
        end
      end
    end
  end
end

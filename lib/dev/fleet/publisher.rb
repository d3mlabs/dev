# typed: strict
# frozen_string_literal: true

require "pathname"
require "time"
require "dev/lifecycle/channel"
require "dev/lifecycle/deployment"
require "dev/lifecycle/gh"
require "dev/lifecycle/head_strategy"
require "dev/lifecycle/publisher"
require "dev/lifecycle/publisher_flag"
require "dev/lifecycle/receipt"
require "dev/lifecycle/shipment"
require "dev/lifecycle/track"
require "dev/lifecycle/workflow_run"
require "dev/lifecycle/workflow_runs"
require "dev/runner_groups"
require "dev/runner_registry"
require "dev/ui"
require_relative "deploy_workflow"
require_relative "enrolled"
require_relative "group_deployer"
require_relative "host_name"
require_relative "host_runs"
require_relative "inventory"
require_relative "management"
require_relative "plan"
require_relative "plan_archive"
require_relative "wait_window"

module Dev
  module Fleet
    # The `runners` channel (plans#105 phase 3, dev#1084): a fleet repo
    # declares it (`deploy: runners: { targets: [fleet] }`,
    # Deps::Registry::Reach::Declaration, as `gh` is reached) and `dev
    # deploy runners --release <v>` lands the release's plan on every
    # host the plan declares. Two halves, in order:
    #
    # - **GitHub**, as the deployer (a login with `admin:org`): the
    #   plan's runner groups converged at the org — created or amended,
    #   pinned to the pools file's `workflows:`, their selection written
    #   from `repos:` (GroupDeployer). A group is written here and
    #   nowhere else: a host's `plan` reports it as observed, its `apply`
    #   never touches it.
    # - **The hosts**: one `workflow_dispatch` of the fleet repo's
    #   `dev-fleet.yml` per host whose management slot is enrolled at the
    #   fleet repo (HostRuns), each run landing on that slot and running
    #   `dev runner apply` on the release's archive as the operator. A
    #   host with no slot has not joined and is named with the remedy.
    #
    # The deploy then watches the runs for a window — `--wait <span>`,
    # the channel's `wait:`, five minutes by default — and ends whole
    # when every host applied, else non-zero naming each host pending (a
    # host that is off applies when it is on; the run sits queued for
    # it), failed (with its run's page) or not joined; what landed is
    # recorded either way, the runs per host in the deployment's facts,
    # which `dev deploy status` reads back against GitHub (#status).
    #
    # Releases only: the job downloads the archive from the fleet repo's
    # release, so a working artifact from the store is refused; `--release
    # <v>` names an older generation the same way. `--dry-run` writes
    # nothing at GitHub — the group diff is printed — and dispatches
    # `verb: plan` instead, each host's frame echoed from its run.
    class Publisher
      extend T::Sig
      include Lifecycle::Publisher

      # The channel's name.
      CHANNEL = "runners"

      # The one option, and the flag that sets it for a deploy.
      WAIT_OPTION = "wait"
      WAIT_FLAG = "--wait"
      OPTIONS = T.let([WAIT_OPTION].freeze, T::Array[String])

      WHEN_FORMAT = "%Y-%m-%d %H:%M UTC"

      # A host's line opens with how it stands. The deploy's own lines go
      # through the Ui, which renders its glyph markup; `deploy status`
      # prints its lines plain beside the ledger's headline, so the same
      # line is spelled in each alphabet.
      Glyphs = T.type_alias { T::Hash[Symbol, String] }
      UI_GLYPHS = T.let({ applied: "{{v}}", failed: "{{x}}", pending: "{{?}}" }.freeze, Glyphs)
      PLAIN_GLYPHS = T.let({ applied: "✓", failed: "✗", pending: "…" }.freeze, Glyphs)

      # The facts' keys: what the deployment's payload carries — the fleet,
      # the generation and the pools (the Inventory's own keys), and per
      # host its run or that it had not joined.
      FLEET_FACT = Inventory::FLEET_FACT
      GENERATION_FACT = Inventory::GENERATION_FACT
      HOSTS_FACT = "hosts"
      RUN_FACT = "run"
      URL_FACT = "url"
      STATUS_FACT = "status"
      CONCLUSION_FACT = "conclusion"
      DISPATCHED_AT_FACT = "dispatched_at"
      JOINED_FACT = "joined"

      # A shipment from the store: the hosts download the plan from the
      # fleet repo's release, so a working artifact reaches no host.
      class UnreleasedPlanError < RuntimeError; end

      # The channel accepted more than one build, or none: a fleet's deploy
      # ships one plan.
      class OneArchiveError < RuntimeError; end

      # The channel's options name a key this publisher does not read.
      class UnknownOptionError < ArgumentError; end

      # @param project_root [Pathname] the fleet repo's checkout, where `gh` resolves from
      # @param ui [Ui] the group frames and the hosts' lines
      # @param groups [GroupDeployer] the GitHub half
      # @param runs [HostRuns] the hosts' half
      # @param plan_archive [PlanArchive] reads the plan out of the shipment
      sig do
        params(project_root: Pathname, ui: Ui, groups: T.nilable(GroupDeployer), runs: T.nilable(HostRuns), plan_archive: PlanArchive).void
      end
      def initialize(project_root:, ui:, groups: nil, runs: nil, plan_archive: PlanArchive.new)
        @project_root = project_root
        @ui = ui
        registry = T.let(RunnerRegistry.new, RunnerRegistry)
        @groups = T.let(groups || GroupDeployer.new(groups: RunnerGroups.new(registry:), reader: Enrolled::GroupReader.new(registry:)), GroupDeployer)
        @runs = T.let(runs || HostRuns.new(registry:, runs: Lifecycle::WorkflowRuns.new(gh: Lifecycle::Gh.new(root: project_root))), HostRuns)
        @plan_archive = plan_archive
      end

      # Pointed: each host's generation is the pointer, moved by every
      # apply — back too, when an older release is deployed.
      sig { override.returns(Lifecycle::HeadStrategy) }
      def head_strategy
        Lifecycle::HeadStrategy::Pointed
      end

      # Any file: the archive is what the fleet builder's stage packaged.
      sig { override.returns(T.nilable(T::Array[Lifecycle::ArtifactKind])) }
      def takes
        nil
      end

      # `--wait <span>`: how long the deploy watches the hosts' runs.
      sig { override.returns(T::Array[Lifecycle::PublisherFlag]) }
      def flags
        [
          Lifecycle::PublisherFlag.new(
            name: WAIT_FLAG, option: WAIT_OPTION,
            desc: "how long to watch the hosts' runs before naming each still pending (5m, 2h, 90s; #{WaitWindow::DEFAULT_SPELLING} by default)",
          ),
        ]
      end

      # Converge the groups, dispatch `apply` to every joined host, watch
      # the runs for the window.
      #
      # @param shipments [Array<Lifecycle::Shipment>] the one plan archive
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track] what the refusal of a working artifact names
      # @param scratch [Pathname] unused: nothing is materialised here
      # @return [Lifecycle::Receipt] every host applied; the runs per host as facts
      # @raise [Lifecycle::Publisher::IncompleteError] a host pending, failed or not joined; the receipt rides along
      # @raise [OneArchiveError]
      # @raise [UnreleasedPlanError]
      # @raise [UnknownOptionError]
      # @raise [WaitWindow::MalformedWaitError]
      # @raise [Dev::RunnerGroups::Error] a group refused (a named group the org lacks, a public repo into an unpinned group)
      # @raise [Dev::RunnerRegistry::QueryError, Dev::RunnerRegistry::AmendError] GitHub refused a group read or write
      # @raise [Lifecycle::Gh::CommandFailedError] a dispatch or a run read was refused
      sig do
        override.params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track, scratch: Pathname)
          .returns(Lifecycle::Receipt)
      end
      def publish(shipments, channel:, track:, scratch:)
        _ = scratch
        shipment = one_shipment(shipments, channel:)
        window = wait_window(channel)
        plan = plan_of(shipment, channel:, track:)
        @groups.converge!(plan, ui: @ui)
        dispatched, unjoined = dispatch_all(plan, verb: DeployWorkflow::APPLY_VERB, asset: shipment.archive.basename.to_s)
        watched = @runs.watch(fleet: plan.generation.fleet, dispatched:, window:)
        receipt = Lifecycle::Receipt.new(summary: summary(plan, watched, unjoined), facts: facts(plan, watched, unjoined))
        incomplete = watched.reject { |entry| entry.run.succeeded? }
        return receipt if incomplete.empty? && unjoined.empty?

        raise Lifecycle::Publisher::IncompleteError.new(
          "deploy #{channel} did not reach every host of #{plan.generation}: #{incomplete_clause(plan, incomplete, unjoined)}", receipt:,
        )
      end

      # The dry run: the group diff as GitHub records it, nothing
      # written; then `plan` dispatched to every joined host and each
      # host's frame echoed from its run once it completes.
      #
      # @param shipments [Array<Lifecycle::Shipment>]
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track]
      # @return [Array<String>]
      # @raise [OneArchiveError]
      # @raise [UnreleasedPlanError]
      # @raise [UnknownOptionError]
      # @raise [WaitWindow::MalformedWaitError]
      # @raise [Dev::RunnerRegistry::QueryError] a group could not be read
      # @raise [Lifecycle::Gh::CommandFailedError] a dispatch or a run read was refused
      sig do
        override.params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel, track: Lifecycle::Track).returns(T::Array[String])
      end
      def preview(shipments, channel:, track:)
        shipment = one_shipment(shipments, channel:)
        window = wait_window(channel)
        plan = plan_of(shipment, channel:, track:)
        lines = @groups.preview(plan).map { |state| "#{state.as_declared? ? "{{v}}" : "{{x}}"} #{state}" }
        dispatched, unjoined = dispatch_all(plan, verb: DeployWorkflow::PLAN_VERB, asset: shipment.archive.basename.to_s)
        lines.concat(unjoined.map { |host| not_joined_line(host, join_command: plan.management.join_command, glyphs: UI_GLYPHS) })
        @runs.watch(fleet: plan.generation.fleet, dispatched:, window:).each do |entry|
          lines.concat(preview_lines(plan, entry))
        end
        lines
      end

      # What GitHub says now of each host the deploy reached for: the
      # recorded run re-read — applied at the generation, pending since
      # the dispatch, failed with its page — or not joined.
      #
      # @param deployment [Lifecycle::Deployment] the channel's latest record
      # @return [Array<String>] one line per host the record names; none for a record without facts
      # @raise [Lifecycle::Gh::CommandFailedError] a run could not be re-read
      sig { override.params(deployment: Lifecycle::Deployment).returns(T::Array[String]) }
      def status(deployment)
        facts = deployment.record.facts
        hosts = facts.fetch(HOSTS_FACT, {})
        return [] unless hosts.is_a?(Hash) && !hosts.empty?

        fleet = facts.fetch(FLEET_FACT).to_s
        generation = facts.fetch(GENERATION_FACT).to_s
        hosts.map do |name, fact|
          host = HostName.new(name.to_s)
          unless fact.is_a?(Hash) && fact.key?(RUN_FACT)
            next not_joined_line(host, join_command: Management.new(fleet:).join_command, glyphs: PLAIN_GLYPHS)
          end

          recorded = Lifecycle::WorkflowRun.new(
            id: Integer(fact.fetch(RUN_FACT)), url: fact.fetch(URL_FACT).to_s, status: fact.fetch(STATUS_FACT).to_s,
            conclusion: fact[CONCLUSION_FACT]&.to_s,
          )
          run = recorded.completed? ? recorded : @runs.view(fleet:, run: recorded)
          host_line(host, run, generation:, dispatched_at: Time.iso8601(fact.fetch(DISPATCHED_AT_FACT).to_s), glyphs: PLAIN_GLYPHS)
        end
      end

      # The declaration as `dev help` renders it.
      sig { returns(String) }
      def to_s
        CHANNEL
      end

      private

      # @param shipments [Array<Lifecycle::Shipment>]
      # @param channel [Lifecycle::Channel]
      # @return [Lifecycle::Shipment] the one
      # @raise [OneArchiveError]
      sig { params(shipments: T::Array[Lifecycle::Shipment], channel: Lifecycle::Channel).returns(Lifecycle::Shipment) }
      def one_shipment(shipments, channel:)
        return T.must(shipments.first) if shipments.one?

        raise OneArchiveError,
          "deploy #{channel} ships one plan, and the channel accepted #{shipments.size} builds (#{shipments.join(", ")}) — " \
            "its `targets:` names the one `builder: fleet` target"
      end

      # The plan the shipment carries, read from the release's archive.
      #
      # @param shipment [Lifecycle::Shipment]
      # @param channel [Lifecycle::Channel]
      # @param track [Lifecycle::Track]
      # @return [Plan]
      # @raise [UnreleasedPlanError]
      sig { params(shipment: Lifecycle::Shipment, channel: Lifecycle::Channel, track: Lifecycle::Track).returns(Plan) }
      def plan_of(shipment, channel:, track:)
        provenance = shipment.provenance
        case provenance
        when Lifecycle::Provenance::Release then @plan_archive.read(shipment.archive)
        when Lifecycle::Provenance::Store
          raise UnreleasedPlanError,
            "deploy #{channel} received #{shipment} from the store (the #{track} track): each host downloads the plan from the fleet " \
              "repo's release, so only a release ships — `dev release <version>`, then `dev deploy #{channel} --release <version>`"
        else
          # simplecov:disable — the sealed provenance has no other variant;
          # T.absurd keeps the static proof.
          T.absurd(provenance)
          # simplecov:enable
        end
      end

      # The window the channel's options (the flag over dev.yml) name.
      #
      # @param channel [Lifecycle::Channel]
      # @return [WaitWindow]
      # @raise [UnknownOptionError]
      # @raise [WaitWindow::MalformedWaitError]
      sig { params(channel: Lifecycle::Channel).returns(WaitWindow) }
      def wait_window(channel)
        unknown = channel.options.keys.map(&:to_s) - OPTIONS
        unless unknown.empty?
          raise UnknownOptionError,
            "channel '#{channel}' sets #{unknown.map(&:inspect).join(", ")}, which the #{CHANNEL} publisher does not read (it reads: #{OPTIONS.join(", ")})"
        end

        spelled = channel.options[WAIT_OPTION]
        spelled.nil? ? WaitWindow.default : WaitWindow.parse(spelled.to_s)
      end

      # One dispatch per host that has joined, in plan order; the hosts
      # that have not, named.
      #
      # @param plan [Plan]
      # @param verb [String]
      # @param asset [String]
      # @return [Array(Array<HostRuns::Dispatched>, Array<HostName>)]
      sig { params(plan: Plan, verb: String, asset: String).returns([T::Array[HostRuns::Dispatched], T::Array[HostName]]) }
      def dispatch_all(plan, verb:, asset:)
        fleet = plan.generation.fleet
        generation = plan.generation.version
        dispatched = T.let([], T::Array[HostRuns::Dispatched])
        unjoined = T.let([], T::Array[HostName])
        plan.hosts.each do |host_plan|
          host = host_plan.host.host_name
          unless @runs.joined?(fleet:, host:)
            unjoined << host
            @ui.note(not_joined_line(host, join_command: plan.management.join_command, glyphs: UI_GLYPHS))
            next
          end

          entry = @ui.spin("Dispatching #{verb} on #{host}") { @runs.dispatch(fleet:, host:, generation:, verb:, asset:) }
          @ui.note("  #{entry.run.url}")
          dispatched << entry
        end
        [dispatched, unjoined]
      end

      # @param host [HostName]
      # @param join_command [String] what joins a host to this fleet
      # @param glyphs [Hash{Symbol => String}] UI_GLYPHS or PLAIN_GLYPHS
      # @return [String]
      sig { params(host: HostName, join_command: String, glyphs: Glyphs).returns(String) }
      def not_joined_line(host, join_command:, glyphs:)
        "#{glyphs.fetch(:failed)} #{host}: not joined — `#{join_command}` on #{host}"
      end

      # A host's line from its run: applied, failed, or pending.
      #
      # @param host [HostName]
      # @param run [Lifecycle::WorkflowRun]
      # @param generation [String]
      # @param dispatched_at [Time]
      # @param glyphs [Hash{Symbol => String}] UI_GLYPHS or PLAIN_GLYPHS
      # @return [String]
      sig { params(host: HostName, run: Lifecycle::WorkflowRun, generation: String, dispatched_at: Time, glyphs: Glyphs).returns(String) }
      def host_line(host, run, generation:, dispatched_at:, glyphs:)
        if run.succeeded?
          "#{glyphs.fetch(:applied)} #{host}: applied at #{generation} (#{(run.updated_at || dispatched_at).utc.strftime(WHEN_FORMAT)})"
        elsif run.completed?
          "#{glyphs.fetch(:failed)} #{host}: failed (#{run.conclusion}) — #{run.url}"
        else
          "#{glyphs.fetch(:pending)} #{host}: pending since #{dispatched_at.utc.strftime(WHEN_FORMAT)} — applies when it is on (#{run.url})"
        end
      end

      # A dry run's lines for one host: its frame echoed from the run, or
      # why there is none yet.
      #
      # @param plan [Plan]
      # @param entry [HostRuns::Dispatched]
      # @return [Array<String>]
      sig { params(plan: Plan, entry: HostRuns::Dispatched).returns(T::Array[String]) }
      def preview_lines(plan, entry)
        unless entry.run.completed?
          return [host_line(entry.host, entry.run, generation: plan.generation.version, dispatched_at: entry.dispatched_at, glyphs: UI_GLYPHS)]
        end

        ["#{entry.host}: #{entry.run.url}", *@runs.frame(fleet: plan.generation.fleet, run: entry.run).map { |line| "  #{line}" }]
      end

      # @param plan [Plan]
      # @param watched [Array<HostRuns::Dispatched>]
      # @param unjoined [Array<HostName>]
      # @return [String] one line: the generation and each host's end
      sig { params(plan: Plan, watched: T::Array[HostRuns::Dispatched], unjoined: T::Array[HostName]).returns(String) }
      def summary(plan, watched, unjoined)
        applied = watched.select { |entry| entry.run.succeeded? }.map { |entry| entry.host.to_s }
        parts = []
        parts << "applied on #{applied.join(", ")}" unless applied.empty?
        incomplete = watched.reject { |entry| entry.run.succeeded? }
        parts << incomplete_clause(plan, incomplete, unjoined) unless incomplete.empty? && unjoined.empty?
        "#{plan.generation}: #{parts.join("; ")}"
      end

      # @param plan [Plan]
      # @param incomplete [Array<HostRuns::Dispatched>] the runs not succeeded
      # @param unjoined [Array<HostName>]
      # @return [String] each host pending, failed or not joined
      sig { params(plan: Plan, incomplete: T::Array[HostRuns::Dispatched], unjoined: T::Array[HostName]).returns(String) }
      def incomplete_clause(plan, incomplete, unjoined)
        pending, failed = incomplete.partition { |entry| !entry.run.completed? }
        parts = []
        unless pending.empty?
          parts << "pending on #{pending.map { |entry| "#{entry.host} (since #{entry.dispatched_at.utc.strftime(WHEN_FORMAT)})" }.join(", ")} — " \
            "each applies when it is on"
        end
        parts << "failed on #{failed.map { |entry| "#{entry.host} (#{entry.run.url})" }.join(", ")}" unless failed.empty?
        parts << "not joined: #{unjoined.join(", ")} — `#{plan.management.join_command}` on each" unless unjoined.empty?
        parts.join("; ")
      end

      # The deployment's facts: the fleet's inventory — the fleet, the
      # generation and the pools the plan puts on the hosts, which an
      # adopter's `dev ci lint` reads (Inventory) — and per host its run
      # — id, page, status and conclusion as last read, when it was
      # dispatched — or that it had not joined.
      #
      # @param plan [Plan]
      # @param watched [Array<HostRuns::Dispatched>]
      # @param unjoined [Array<HostName>]
      # @return [Hash{String => Object}]
      sig { params(plan: Plan, watched: T::Array[HostRuns::Dispatched], unjoined: T::Array[HostName]).returns(Lifecycle::Receipt::Facts) }
      def facts(plan, watched, unjoined)
        hosts = watched.to_h do |entry|
          [
            entry.host.to_s,
            {
              RUN_FACT => entry.run.id, URL_FACT => entry.run.url, STATUS_FACT => entry.run.status, CONCLUSION_FACT => entry.run.conclusion,
              DISPATCHED_AT_FACT => entry.dispatched_at.utc.iso8601,
            },
          ]
        end
        unjoined.each { |host| hosts[host.to_s] = { JOINED_FACT => false } }
        Inventory.of(plan).to_facts.merge(HOSTS_FACT => hosts)
      end
    end
  end
end

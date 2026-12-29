# typed: strict
# frozen_string_literal: true

require "date"
require "etc"
require "set"
require "socket"
require "stringio"

require "dev/data_root"
require "dev/deps/dependency"
require "dev/disk_usage"
require "dev/fleet/host_record"
require "dev/fleet/management"
require "dev/host_reach"
require "dev/job_identity"
require "dev/job_identity/darwin"
require "dev/job_identity/in_container"
require "dev/job_identity/linux"
require "dev/lifecycle/byte_size"
require "dev/operator_edge"
require "dev/platform"
require "dev/reach"
require "dev/reach_fact"
require "dev/privileged_steps"
require "dev/retired_job_hook"
require "dev/runner_discovery"
require "dev/runner_family"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/runner_slots"
require "dev/runner_teardown"
require "dev/job_gh_token"
require "dev/runner_user"
require "dev/runner_work_tree"
require "dev/settings"
require "dev/slot_registration"
require "dev/ui"
require "dev/version"
require "dev/wsl_conf"
require "dev/wsl_host"
require "dev/wsl_runner_host"

module Dev
  # `dev runner status` — the inspect-only counterpart of the three
  # runner verbs. Nothing here mutates and nothing is recorded: every
  # fact is re-derived from the host or GitHub each time. Status is the
  # machine's view; the enclosing checkout's dev.yml lends its roles —
  # declared, or referenced and read as the declaring project's own —
  # and each slot's record lends the role it was enrolled against
  # (RecordedRoles: its checkout's declarations, its role's address), so
  # a slot is held against its declaration from any directory — except a
  # role's record naming no address, dev's shape before it kept one,
  # which lends nothing and is drift on the slot's line
  # (SlotRegistration#role_without_address?). A slot of a role no
  # declaration at hand names is known by its pool (RunnerRole.pooled):
  # its reach is read and shown, not verified.
  #
  # Three facts, three verbs. The **host** is converged or not — the
  # runner user, each confined identity, the WSL side, the tooling —
  # and `dev runner up` is every red host line's remedy (HOST_REMEDY).
  # A role's **slots** are enrolled, at a scope, reaching what the role
  # obliges — or not, and `dev runner register` is the remedy: the
  # recorded run when the slot keeps one, else the run by the role's
  # address (RunnerRole#address) from any directory. This checkout's
  # **access** to a role's pool is granted or not, and `dev runner
  # grant` is the remedy (#report_admission, #report_demanded_roles). No
  # remedy names a checkout to run from.
  #
  # The report is framed by **subject**: the host first, then one frame
  # per **family** — this host's slots of one role at one scope in one
  # group (RunnerFamily) — roles by name, the build host last, each
  # titled by its **id** (`d3mlabs:ai-flow:agent · slots: 3`,
  # RunnerFamily::Id): what `status`, `unregister` and `grant` take
  # back, so a remedy about a family or a slot spells the id and never a
  # dir. Every line is a fact: a
  # subject, a property, what is expected of it and by whom (GitHub, the
  # slot's role, the host rule), what was observed, and the remedy when
  # they differ. `{{v}}` when they agree, `{{x}}` when they do not,
  # `{{?}}` when this account cannot tell.
  #
  # A family's **reach** is one fact in three clauses, read from the
  # job's side — from which repos, via which workflows, selected by
  # which labels (Reach) — computed from GitHub and held against what the
  # role obliges (ReachFact). Whether the family is registered at a repo
  # or at an org is not a frame of its own: scope only decides who fixes
  # the first clause, and the mechanism — the runner group, its
  # visibility, its pin, the repo registration — is named only as
  # evidence under a ✗. An org family's frame then says whether this
  # checkout's repo is **granted** the pool, when the repo is of the
  # pool's org.
  #
  # **Slot facts fold**: online on GitHub, service installed, who runs
  # it, no job-started hook left from dev 0.9.x (RetiredJobHook), on the
  # Mac rule the jobs' gh token in its `.env` (JobGhToken), and for a
  # slot whose role has a job identity its `_work` tree — identical across a
  # family's slots → one line naming the slots; a slot that deviates
  # breaks out as its own ✗ line with its dir.
  #
  # The host frame holds host-level subjects only: the Linux host rule's
  # runner user (its existence, toolchain, gh login and token expiry, and
  # what that login can read of a checkout's lock), each job identity
  # (JobIdentity's inspection, when a family of a role with one is
  # enrolled or the user is on the host), the
  # WSL runner host (WslRunnerHost, inside a WSL2 distro), and the host
  # tooling against the org Brewfile.
  #
  # After the frames: every **orphaned runner dir** — binaries and no
  # enrollment, named by no family (RunnerDiscovery#orphans) — with its
  # size and the two things an operator does with one (dev#1061); then,
  # in a checkout, for each role the checkout's dev.yml
  # demands that no family here reaches, whether the repo is granted the
  # role's pool — asked of GitHub, since the pool's slots may be on
  # another host — then the `reaches:` footer naming what the repo's jobs
  # reach and, for a role they do not, the verb; then the posture —
  # slots, facts, drifted.
  #
  # `--check` (#check) is the host frame and the posture alone, GitHub
  # not asked: what a job runs on its own identity after every `dev up`,
  # so a host whose posture is behind the running dev's contract goes red
  # in the job rather than waiting for a human's `status`. Posture is
  # `dev runner up`'s to converge, the operator's — a job inspects it and
  # refuses to be quiet, and rewrites none of it.
  class RunnerStatus
    extend T::Sig

    # `--check` found red facts. The ledger above names each with its
    # remedy; the message sums them. A RuntimeError so the CLI boundary
    # prints it and exits 1 — the job's step goes red, the run log holds
    # the ledger.
    class PostureDriftError < RuntimeError; end

    # What every red host fact names: the operator's converge.
    HOST_REMEDY = "run `dev runner up`"

    # Whether a checkout reaches a role it demands through the role's
    # pool at GitHub: reached, missing (with the verb that admits it), or
    # unverified when the pool could not be read.
    class Admission < T::Struct
      extend T::Sig

      const :reached, T::Boolean
      const :remedy, T.nilable(String)

      REACHED = T.let(new(reached: true, remedy: nil), Admission)
      UNVERIFIED = T.let(new(reached: false, remedy: nil), Admission)

      class << self
        extend T::Sig

        # @param remedy [String] the verb that would admit the repo
        # @return [Admission]
        sig { params(remedy: String).returns(Admission) }
        def missing(remedy)
          new(reached: false, remedy: remedy)
        end
      end
    end

    # The verbs a red slot or access fact names.
    REGISTER = "dev runner register"
    GRANT = "dev runner grant"
    APPLY = "dev runner apply"

    # The `fleet:` clause of a family no fleet holds, on a host no fleet
    # deployed: what an undeployed host reads.
    NO_FLEET = "none — declared by no fleet"

    # A host with no slot: how one is enrolled, from anywhere.
    NONE_ENROLLED = T.let(
      "No runners enrolled on this host (`#{REGISTER} --role owner/repo:<name>` enrolls it in a role from any " \
        "directory; bare `#{REGISTER}` in a checkout, its build host).".freeze,
      String,
    )

    # Why a slot has no GitHub record under `--check`: not lost — not asked.
    NOT_ASKED = "not asked (--check reads the host alone)"

    # Days of token life left under which the line turns red.
    EXPIRY_WARNING_DAYS = 30

    # The response header a classic PAT with an expiry carries.
    EXPIRATION_HEADER = T.let(/^github-authentication-token-expiration:\s*(\d{4}-\d{2}-\d{2})/i, Regexp)

    # The environment tokens gh prefers over a stored login, in the order
    # it reads them. A job carries one (dev#1001).
    GH_ENV_TOKENS = T.let(%w[GH_TOKEN GITHUB_TOKEN].freeze, T::Array[String])

    # What runs the runner service on each OS, named in the host frame.
    SERVICE_MANAGERS = T.let({ "darwin" => "launchd", "linux" => "systemd" }.freeze, T::Hash[String, String])

    # The hanging indent of a reach fact's second and third clauses: the
    # width of the glyph, its space, and `reach: `.
    CLAUSE_INDENT = T.let(" " * "✓ reach: ".length, String)

    # The indent of a family's own line after its slot facts: the width
    # of the glyph and its space, so it reads under the facts' text.
    FACT_INDENT = T.let(" " * "✓ ".length, String)

    # The roles a slot's registration record names — its recorded
    # checkout's declarations (SlotRegistration#checkout), the declaration
    # at its role's address (#role_address): what a slot is held against
    # wherever status runs, so the directory it runs from stops mattering.
    # The CLI reads them, since a dev.yml, a lock and a gh read are its.
    module RecordedRoles
      extend T::Sig
      extend T::Helpers
      interface!

      # @param registration [Dev::SlotRegistration] the slot's record
      # @param remote [Boolean] whether declarations are read from GitHub — the
      #   checkout's references, the record's address — which `--check` skips
      # @return [Hash{String => Dev::RunnerRole}] the roles bound to their
      #   projects, by name; empty when nothing recorded declares one
      sig { abstract.params(registration: SlotRegistration, remote: T::Boolean).returns(T::Hash[String, RunnerRole]) }
      def roles_of(registration, remote:); end
    end

    # No record is read: the roles at hand are all there is.
    class NoRecordedRoles
      extend T::Sig
      include RecordedRoles

      sig { override.params(registration: SlotRegistration, remote: T::Boolean).returns(T::Hash[String, RunnerRole]) }
      def roles_of(registration, remote:)
        {}
      end
    end

    NO_RECORDED_ROLES = T.let(NoRecordedRoles.new.freeze, RecordedRoles)

    # @param discovery [Dev::RunnerDiscovery] this host's enrollments
    # @param registry [#find, #runner_groups, #group_repositories, #repository] the GitHub-side reader (never mutates here)
    # @param ui [Dev::Ui] where the report is rendered: a frame per subject, a note per fact
    # @param executor [#quiet?, #capture] probe seam (never mutates)
    # @param operator [String] who is running status — the account the
    #   runner-user probes are made from
    # @param host [String] this machine's name, the host frame's title
    # @param host_os [String] "darwin" / "linux" / "windows"
    # @param host_identity [Dev::RunnerUser, nil] the Linux host rule's user; nil elsewhere
    # @param roles [Hash{String => Dev::RunnerRole}] the roles at hand, by name: what the
    #   enclosing checkout's dev.yml demands — its declarations bound to it, its
    #   references bound as the declaring projects' own roles
    # @param recorded_roles [RecordedRoles] reads the roles a slot's record
    #   names; they stand beneath `roles`
    # @param container_required [Boolean] whether the served repo's lock pins an image
    # @param identity_factory [Proc] builds the job identity for a user, whose
    #   inspection methods answer that identity's host facts — for the
    #   enclosing checkout's container fact, which on Linux picks the
    #   in-container adapter; injected for tests
    # @param brewfile_path [String, nil] the org Brewfile (nil when none ships)
    # @param pins [Array<Dev::Deps::Dependency>] the enclosing checkout's lock, when run in one
    # @param repo [String, nil] the enclosing checkout's "owner/repo", when run in one — the
    #   repo whose access to each pool is reported and whose jobs the footer says what they reach
    # @param reach_factory [Proc] builds the host reach check for an identity; injected for tests
    # @param wsl_runner_host [Dev::WslRunnerHost, nil] the WSL runner host's
    #   facts; nil off WSL
    # @param steps [#session!] the sudo session the report opens once, at a
    #   terminal, before probing as the runner user (PrivilegedSteps)
    # @param host_records [Dev::Fleet::HostRecord::Store] the fleets this host joined (dev#1208):
    #   the name the host frame carries, the management slots expected here
    # @param operator_edge_factory [Proc] the operator's sudoers edge over the host rule's user,
    #   read as a host fact on a Linux host that joined a fleet
    sig do
      params(
        ui: Dev::Ui,
        discovery: Dev::RunnerDiscovery,
        registry: T.untyped,
        executor: T.untyped,
        operator: String,
        host: String,
        host_os: String,
        host_identity: T.nilable(Dev::RunnerUser),
        roles: T::Hash[String, RunnerRole],
        recorded_roles: RecordedRoles,
        container_required: T::Boolean,
        identity_factory: T.proc.params(user: String).returns(JobIdentity),
        brewfile_path: T.nilable(String),
        pins: T::Array[Deps::Dependency],
        repo: T.nilable(String),
        reach_factory: T.proc.params(identity: Dev::RunnerUser).returns(T.nilable(HostReach)),
        wsl_runner_host: T.nilable(WslRunnerHost),
        steps: T.untyped,
        host_records: Dev::Fleet::HostRecord::Store,
        operator_edge_factory: T.proc.params(runner_user: Dev::RunnerUser).returns(OperatorEdge),
      ).void
    end
    def initialize(ui:, discovery: Dev::RunnerDiscovery.new, registry: Dev::RunnerRegistry.new,
                   executor: JobIdentity::Executor.new,
                   operator: T.must(Etc.getpwuid(Process.uid)).name,
                   host: Socket.gethostname,
                   host_os: Platform.os,
                   host_identity: Dev::RunnerUser.for_host(ui:),
                   roles: {},
                   recorded_roles: NO_RECORDED_ROLES,
                   container_required: false,
                   identity_factory: ->(user) {
                     JobIdentity.for_host(user: user, ui:, runner_user: host_identity&.name, executor: executor, containerized: container_required)
                   },
                   brewfile_path: self.class.default_brewfile_path,
                   pins: [],
                   repo: nil,
                   reach_factory: ->(identity) { HostReach.new(identity: identity, gh_argv: ->(cmd) { gh_as_runner_user(*cmd) }) },
                   wsl_runner_host: WslRunnerHost.for_host,
                   steps: PrivilegedSteps.new(purpose: "read the runner user's facts"),
                   host_records: Dev::Fleet::HostRecord::Store.new,
                   operator_edge_factory: ->(runner_user) {
                     OperatorEdge.new(operator: operator, runner_user: runner_user.name, homes: [Dir.home, runner_user.home])
                   })
      @steps = steps
      @host_records = host_records
      @operator_edge_factory = operator_edge_factory
      @runner_reachable = T.let(nil, T.nilable(T::Boolean))
      @wsl_runner_host = wsl_runner_host
      @host_identity = host_identity
      @host = host
      @host_os = host_os
      @pins = pins
      @repo = repo
      @reach_factory = reach_factory
      @discovery = T.let(host_identity ? discovery.also_under(host_identity.home) : discovery, Dev::RunnerDiscovery)
      @registry = registry
      @ui = ui
      @executor = executor
      @operator = operator
      @roles = roles
      @recorded_roles = recorded_roles
      # The record the host's own red facts read which dev made the host
      # from, and the slot facts name as their register run: the first
      # among this host's slots.
      @registration = T.let(nil, T.nilable(SlotRegistration))
      # The fleets that deployed this host (`dev runner apply`, plans#105),
      # every one the records name — a host carries several owners' fleets
      # (dev#1207), and a family is held against its own owner's alone
      # (#deploying_fleet_of); empty on a host no fleet deployed.
      @host_fleets = T.let([], T::Array[String])
      @identity_factory = identity_factory
      @identities = T.let({}, T::Hash[String, JobIdentity])
      @brewfile_path = brewfile_path
      @container_required = container_required
      @facts = T.let(0, Integer)
      @drifted = T.let(0, Integer)
      @reaches = T.let({}, T::Hash[RunnerFamily, Reach])
      # Each org's runner → group map, read once per report; the error
      # when the read failed (raised again at the reach, see #group_of).
      @runner_groups = T.let({}, T::Hash[String, T.any(T::Hash[Integer, RunnerRegistry::Group], RunnerRegistry::QueryError)])
    end

    class << self
      extend T::Sig

      # The org Brewfile beside the system config, when a deployment ships one.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def default_brewfile_path
        system_config = Dev::Settings.new.system_config_path
        system_config && File.join(File.dirname(system_config), "Brewfile")
      end
    end

    # Render the report: the host's frame, a frame per family, then — in
    # a checkout — the roles it demands that no family here reaches, the
    # `reaches:` footer, and the posture line bare. The terminal frames
    # and colours them; a pipe reads the same facts plain.
    #
    # With a selector — a family id or a prefix of one, read off a
    # frame's title — only what it covers: the families under it, a slot
    # id its one slot (the frame titled by the slot's id); a group prefix
    # adds the group's own frame — which repos GitHub selects into it
    # (#report_group). The host frame, the orphans and the checkout's
    # footer are the whole host's and are left out.
    #
    # @param selector [Dev::RunnerFamily::Id, nil] what to report; nil for everything
    # @return [void]
    sig { params(selector: T.nilable(RunnerFamily::Id)).void }
    def report(selector = nil)
      open_sudo_session
      slots = @discovery.enrollments.map { |enrollment| slot_of(enrollment) }
      families = RunnerFamily.of(slots, declared: roles_at_hand(slots, remote: true))
      @registration = families.filter_map(&:registration).first
      @host_fleets = families.filter_map { |family| family.registration&.fleet }.uniq
      return report_selection(families, selector) if selector

      report_host(families)
      families.each { |family| report_family(family) }
      @ui.note(NONE_ENROLLED) if families.empty?
      report_orphans
      report_invocation(families)
      report_posture(families)
    end

    # `--check`: the host's frame, then the posture — today's host against
    # today's contract, nothing recorded and GitHub not asked. The family
    # frames are skipped: reach, online, labels and group need the org
    # token and are the human's `dev runner status`. Which roles are
    # enrolled is read from the records' pools (RunnerFamily::Slot#role,
    # as for a slot GitHub has lost), so an org family of a declared role
    # still brings its job identity's facts in; a repo-scoped one names
    # no pool, and the identity's user on the host stands in for it
    # (#job_identity_facts). Fast and token-free, so every job runs it on
    # its own identity, and a red fact is the exit status.
    #
    # @return [void]
    # @raise [PostureDriftError] when any fact is red
    sig { void }
    def check
      slots = @discovery.enrollments.map do |enrollment|
        RunnerFamily::Slot.new(enrollment: enrollment, runner: nil, query_error: NOT_ASKED, registration: SlotRegistration.read(enrollment.dir))
      end
      families = RunnerFamily.of(slots, declared: roles_at_hand(slots, remote: false))
      @registration = families.filter_map(&:registration).first
      report_host(families)
      report_posture(families)
      return if @drifted.zero?

      raise PostureDriftError,
        "host posture: #{@drifted} of #{plural(@facts, "fact")} drifted — the red lines above name each remedy " \
        "(`dev runner up` converges the host; `dev up` the tooling)"
    end

    private

    # The runner user's facts — its login, the edge it holds to each job
    # identity, that identity's rules — are read *as* the runner user,
    # which on the Linux rule is not the operator: one sudo session up
    # front (a password once, at a terminal), and the `-n` probes ride
    # it. Nothing to open when the operator is the runner user (a job),
    # or there is no rule (a Mac). A session that cannot open — declined,
    # or no terminal — is not an error here: the probes then read `{{?}}`
    # with the command that can tell. `--check` never opens one.
    sig { void }
    def open_sudo_session
      return unless probing_through_runner_user?

      @steps.session!
    rescue PrivilegedSteps::StepFailedError, PrivilegedSteps::SudoRequiredError
      nil
    end

    # Whether the runner user's facts are reached through sudo: there is
    # a host rule and its user is not who is running status.
    sig { returns(T::Boolean) }
    def probing_through_runner_user?
      identity = @host_identity
      !identity.nil? && identity.name != @operator
    end

    # A probe made as the runner user, the way a job exercises the host:
    # through `sudo -n` when the operator is someone else, bare when the
    # operator is the runner user (a job on its own identity) or there is
    # no runner user (a Mac, whose enrollments are the operator's own).
    #
    # @param cmd [Array<String>]
    # @return [Array<String>]
    sig { params(cmd: String).returns(T::Array[String]) }
    def as_runner_user(*cmd)
      identity = @host_identity
      probing_through_runner_user? && identity ? T.unsafe(identity).probe_argv(*cmd) : cmd
    end

    # A gh probe as the runner user, reading its *stored* login — the
    # credential a job without a token of its own, and the container's
    # gh, run on. Through sudo the environment is reset, so the stored
    # login is what answers; bare (a job, whose environment carries the
    # App's token) gh would answer for that token instead — `gh auth
    # status` green, `gh api user` empty for an installation token — so
    # the tokens are taken out of the probe's environment (dev#1001).
    #
    # @param cmd [Array<String>] the gh arguments
    # @return [Array<String>]
    sig { params(cmd: String).returns(T::Array[String]) }
    def gh_as_runner_user(*cmd)
      gh = ["gh"] + cmd
      return as_runner_user(*T.unsafe(gh)) if probing_through_runner_user?

      ["env"] + GH_ENV_TOKENS.flat_map { |key| ["-u", key] } + gh
    end

    # Whether probes as the runner user can be made at all: trivially
    # when none goes through sudo, else whether `sudo -n` lets the
    # operator act as the runner user (the session opened, or a
    # credential cached). One probe, kept.
    sig { returns(T::Boolean) }
    def runner_user_reachable?
      reachable = @runner_reachable
      return reachable unless reachable.nil?

      @runner_reachable = !probing_through_runner_user? || @executor.quiet?(*as_runner_user("true"))
    end

    # The sum of the run: how many slots this host holds, how many facts
    # were inspected, how many drifted.
    #
    # @param families [Array<Dev::RunnerFamily>]
    sig { params(families: T::Array[RunnerFamily]).void }
    def report_posture(families)
      slots = families.sum { |family| family.slots.length }
      @ui.note("posture: #{plural(slots, "slot")} · #{plural(@facts, "fact")} · #{@drifted} drifted")
    end

    # One fact: counted, and a drift when not ok.
    #
    # @param ok [Boolean]
    # @param description [String]
    sig { params(ok: T::Boolean, description: String).void }
    def line(ok, description)
      @facts += 1
      @drifted += 1 unless ok
      @ui.note("#{ok ? "{{v}}" : "{{x}}"} #{description}")
    end

    # A fact this account cannot inspect: neither ok nor a finding, so
    # neither glyph — a `{{x}}` that is wrong once is ignored when it is
    # right. The description says how to find out.
    #
    # @param description [String]
    sig { params(description: String).void }
    def unknown(description)
      @facts += 1
      @ui.note("{{?}} #{description}")
    end

    # A continuation of the fact above it, under the hanging indent.
    #
    # @param text [String]
    sig { params(text: String).void }
    def clause(text)
      @ui.note("#{CLAUSE_INDENT}#{text}")
    end

    # @param count [Integer]
    # @param noun [String]
    # @return [String] "1 slot", "3 slots"
    sig { params(count: Integer, noun: String).returns(String) }
    def plural(count, noun)
      "#{count} #{noun}#{"s" unless count == 1}"
    end

    # --- slots and families ------------------------------------------------

    # An enrollment with GitHub's record of it: the runner, nil when
    # GitHub has lost it, and the error when GitHub could not be asked;
    # for a listed org slot, the group GitHub has it in — what files the
    # slot in its family, since the `.runner` record names the group it
    # was registered into, not the one register has since moved it to.
    # A group lookup that fails leaves the group unread (the reach line
    # reports the error) and the record's pool stands in.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @return [Dev::RunnerFamily::Slot]
    sig { params(enrollment: RunnerDiscovery::Enrollment).returns(RunnerFamily::Slot) }
    def slot_of(enrollment)
      registration = SlotRegistration.read(enrollment.dir)
      runner = @registry.find(scope: enrollment.scope, name: enrollment.name)
      group = runner && !enrollment.scope.include?("/") ? group_of(enrollment.scope, runner.id) : nil
      RunnerFamily::Slot.new(enrollment: enrollment, runner: runner, query_error: nil, group: group, registration: registration)
    rescue RunnerRegistry::QueryError => e
      RunnerFamily::Slot.new(enrollment: enrollment, runner: nil, query_error: e.message, registration: registration)
    end

    # The roles the slots are held against: what each slot's record names
    # (read once per distinct record — a family's slots share one), under
    # the roles at hand — a declaration in the directory status runs from
    # speaks for its own repo first. A role's record naming no address
    # (SlotRegistration#role_without_address?) lends nothing: the spelling
    # that knew a role by its checkout alone is retired, and the slot is
    # reported as drift instead (#recorded_address_fact).
    #
    # @param slots [Array<Dev::RunnerFamily::Slot>]
    # @param remote [Boolean] whether the records' references and addresses are read (a read of GitHub)
    # @return [Hash{String => Dev::RunnerRole}]
    sig { params(slots: T::Array[RunnerFamily::Slot], remote: T::Boolean).returns(T::Hash[String, RunnerRole]) }
    def roles_at_hand(slots, remote:)
      records = slots.filter_map(&:registration).reject(&:role_without_address?)
        .uniq { |registration| [registration.checkout, registration.role_address, registration.role_ref] }
      recorded = records.map { |registration| @recorded_roles.roles_of(registration, remote:) }
      recorded.reduce({}) { |all, roles| all.merge(roles) }.merge(@roles)
    end

    # The register run a red slot fact names: the recorded one, the role
    # by its address and from where (SlotRegistration#remedy) — with which
    # dev wrote it when that is not this one.
    #
    # @param registration [Dev::SlotRegistration] the slot's or family's record
    # @return [String]
    sig { params(registration: SlotRegistration).returns(String) }
    def register_remedy(registration)
      under = registration.registered_under
      under ? "#{registration.remedy}; #{under}" : registration.remedy
    end

    # The remedy a red host fact names — the runner user, the toolchain's
    # owner, the WSL side, a job identity's edge or rules: `dev runner up`,
    # the operator's, from any directory. A job inspects these facts and
    # rewrites none; which dev made the host rides along when the record
    # says it is not this one, so a posture change in a dev release reads
    # apart from a host that drifted on its own.
    #
    # @return [String]
    sig { returns(String) }
    def host_remedy
      under = @registration&.registered_under
      under ? "#{HOST_REMEDY}; #{under}" : HOST_REMEDY
    end

    # The group GitHub has a runner in at the org, from the org's groups
    # read once per report (RunnerRegistry#runner_groups). nil when no
    # group lists it, or the read failed — the failure is kept and raised
    # again where the reach is reported, so the family's line says why.
    #
    # @param org [String]
    # @param runner_id [Integer]
    # @return [Dev::RunnerRegistry::Group, nil]
    sig { params(org: String, runner_id: Integer).returns(T.nilable(RunnerRegistry::Group)) }
    def group_of(org, runner_id)
      @runner_groups[org] ||= begin
        @registry.runner_groups(org: org)
      rescue RunnerRegistry::QueryError => e
        e
      end
      by_runner = @runner_groups.fetch(org)
      by_runner.is_a?(RunnerRegistry::QueryError) ? nil : by_runner[runner_id]
    end

    # #group_of's read for the reach: the group, or the read's error raised.
    #
    # @raise [RunnerRegistry::QueryError]
    sig { params(org: String, runner_id: Integer).returns(T.nilable(RunnerRegistry::Group)) }
    def group_for_reach(org, runner_id)
      group = group_of(org, runner_id)
      cached = @runner_groups.fetch(org)
      raise cached if cached.is_a?(RunnerRegistry::QueryError)

      group
    end

    # What a selector covers, and nothing else: the family frames under
    # it — a slot id, its one slot — a group prefix's own frame first,
    # then the posture of what was shown. A selector nothing here
    # answers to says so, naming what this host has.
    #
    # @param families [Array<Dev::RunnerFamily>] this host's
    # @param selector [Dev::RunnerFamily::Id]
    sig { params(families: T::Array[RunnerFamily], selector: RunnerFamily::Id).void }
    def report_selection(families, selector)
      report_group(selector) if selector.group_prefix?
      selected = families.filter_map { |family| select_family(family, selector) }
      if selected.empty?
        has = families.empty? ? "no family" : families.map { |family| family.id.to_s }.join(", ")
        @ui.note("{{x}} nothing on this host answers to #{selector} (this host has #{has})")
        return
      end

      selected.each { |family| report_family(family, title: family.slots.length == 1 && selector.slot? ? family.slot_id(T.must(family.slots.first)).to_s : nil) }
      report_posture(selected)
    end

    # The family as the selector sees it: whole when the selector covers
    # its id, cut to the one slot when the selector is a slot of it, nil
    # when the selector names neither.
    #
    # @param family [Dev::RunnerFamily]
    # @param selector [Dev::RunnerFamily::Id]
    # @return [Dev::RunnerFamily, nil]
    sig { params(family: RunnerFamily, selector: RunnerFamily::Id).returns(T.nilable(RunnerFamily)) }
    def select_family(family, selector)
      return family if selector.covers?(family.id)
      return nil unless selector.slot? && selector.family.covers?(family.id)

      slot = family.slots.find { |candidate| candidate.number == selector.slot }
      slot && RunnerFamily.new(scope: family.scope, role: family.role, slots: [slot], group_name: family.group_name)
    end

    # A group's own frame, for a group prefix: whether the group exists
    # at the org and which repos it selects — the selection `grant`
    # edits — or that it is open to every repo of the org.
    #
    # @param group_id [Dev::RunnerFamily::Id] `<org>:<group>`
    sig { params(group_id: RunnerFamily::Id).void }
    def report_group(group_id)
      org = group_id.org
      name = T.must(group_id.group)
      @ui.frame("group: #{group_id}") do
        group = @registry.group(org: org, name: name)
        if group.nil?
          line(false, "no runner group `#{name}` at #{org} — `#{REGISTER} --role <address>` on a host makes a declared role's")
        elsif !group.selected?
          line(true, "open to every #{org} repo")
        else
          selected = @registry.group_repositories(org: org, group_id: group.id).map(&:full_name).sort
          granted = selected.empty? ? "selects no repo — `#{GRANT} <#{org}/repo> #{group_id}` admits one" : "granted: #{selected.join(", ")}"
          line(!selected.empty?, granted)
        end
      rescue RunnerRegistry::QueryError => e
        unknown("cannot read group `#{name}` at #{org} — #{e.message}")
      end
    end

    # One family's frame: what it is, its reach, then its slots.
    #
    # @param family [Dev::RunnerFamily]
    # @param title [String, nil] a title in place of the family's own — a slot's id
    sig { params(family: RunnerFamily, title: T.nilable(String)).void }
    def report_family(family, title: nil)
      @ui.frame(title || family_title(family)) do
        @ui.note("#{FACT_INDENT}#{family_scope_line(family)}")
        report_fleet_drift(family)
        report_group_drift(family)
        report_reach(family)
        report_admission(family)
        report_slots(family)
      end
    end

    # The frame's title: the family's id and its size — `d3mlabs:ai-flow:agent
    # · slots: 3`, `JPDuchesne/snappy:build-host · slots: 1`. The id is
    # what `status`, `unregister` and `grant` take back, and nothing else
    # on screen says it: the slot dirs are named from history (an org
    # slot in a repo-named dir), and a lone family has no sibling to be
    # told apart from.
    #
    # @param family [Dev::RunnerFamily]
    # @return [String]
    sig { params(family: RunnerFamily).returns(String) }
    def family_title(family)
      "#{family.id} · slots: #{family.slots.length}"
    end

    # The frame's first line, the id's segments named one by one —
    # `scope: org d3mlabs · group: ai-flow · role: agent · from:
    # d3mlabs/ai-flow:agent@v1` — so a reader new to the id learns its
    # grammar from the title above it. A family a fleet holds (its record
    # names the fleet `dev runner apply` stamped, plans#105) says so where
    # `from:` would go — `fleet: d3mlabs/fleet@1.4.0` — the plan being
    # where its role is read from; otherwise a role read at an address
    # says where (`from:`), and a builtin (`role: agent (builtin)`), or
    # a role known by its pool alone, says what its slots advertise
    # (`labels:`). A family held by no fleet, on a host no fleet of its
    # owner deployed, reads `fleet: none — declared by no fleet` after
    # that. A fleet's management slot (dev#1208) reads `role: fleet
    # (management slot) · fleet: <fleet> · user: <operator>`: the host's
    # hands for that fleet, run as the operator.
    #
    # @param family [Dev::RunnerFamily]
    # @return [String]
    sig { params(family: RunnerFamily).returns(String) }
    def family_scope_line(family)
      values = ["scope: #{family.org_scoped? ? "org" : "repo"} #{family.scope}"]
      if family.role.management?
        values << "role: #{family.role.name} (management slot)" << "fleet: #{family.registration&.fleet}" << "user: #{@operator}"
        return values.join(" · ")
      end

      values << "group: #{family.group_name}" if family.group_name
      values << "role: #{family.role.name}#{" (builtin)" if family.role.builtin?}"
      fleet = family.registration&.fleet_generation
      address = family.role.address
      values << if fleet
        "fleet: #{fleet}"
      else
        address ? from_clause(family, address) : "labels: #{family.role.labels.empty? ? "none" : family.role.labels.join(",")}"
      end
      values << "fleet: #{NO_FLEET}" if fleet.nil? && deploying_fleet_of(family).nil?
      values.join(" · ")
    end

    # On a host a fleet deployed, a family whose record names no fleet
    # and is scoped to that fleet's owner is one the plan does not
    # declare — enrolled by hand, or left from before the fleet — and is
    # drift: the fleet's `plan` lists it as a retire, `apply` performs
    # it, or the pools file gains the family. A family of another owner
    # is that owner's fleet's to judge (dev#1207), and is no drift of
    # this one.
    #
    # @param family [Dev::RunnerFamily]
    sig { params(family: RunnerFamily).void }
    def report_fleet_drift(family)
      return if family.registration&.fleet

      fleet = deploying_fleet_of(family)
      return if fleet.nil?

      line(false, "declared by no fleet — #{fleet} deployed this host and its plan does not declare #{family.id}: " \
        "`#{APPLY} <archive>` retires it, or the fleet's pools file gains it")
    end

    # The fleet that deployed this host and speaks for the family: the
    # one among the records' fleets whose owner is the family's org (the
    # org of an org-scoped id, the repo's owner of a repo-scoped one,
    # compared as GitHub does, case-blind); nil when no fleet of that
    # owner deployed here.
    #
    # @param family [Dev::RunnerFamily]
    # @return [String, nil] the fleet repo, "owner/repo"
    sig { params(family: RunnerFamily).returns(T.nilable(String)) }
    def deploying_fleet_of(family)
      @host_fleets.find { |fleet| fleet.split("/").first.to_s.casecmp?(family.id.org) }
    end

    # Where the role was read — the address, at the ref the record kept
    # — and, for a family that keeps its record, the declaration then
    # against now (RunnerFamily#declaration_drift): `from:
    # d3mlabs/ai-flow:agent@v1 — registered at 1.2.4, series now 1.2.6,
    # declaration unchanged`, or the changes the slots are behind by and
    # the register that catches them up. The versions name the sides of
    # a difference the family's red facts already count, so the line is
    # not a fact of its own; a record without a version is not red for
    # that alone.
    #
    # @param family [Dev::RunnerFamily]
    # @param address [Dev::RunnerRole::Address] the role's, at no ref
    # @return [String]
    sig { params(family: RunnerFamily, address: RunnerRole::Address).returns(String) }
    def from_clause(family, address)
      drift = family.declaration_drift
      return "from: #{address}" unless drift

      ref = family.registration&.role_ref
      read_at = ref ? address.at(ref) : address
      drift.unchanged? ? "from: #{read_at} — #{drift}" : "from: #{read_at} — #{drift} → #{remedy(family)}"
    end

    # An org family whose slots sit in a group other than the one its
    # role's declaration names — a slot `register` has not yet placed
    # (RunnerGroups#place!), or moved by hand — is drift: the id names
    # where the slots are, and this line where they should be. The
    # register that enrolled the family places them.
    #
    # @param family [Dev::RunnerFamily]
    sig { params(family: RunnerFamily).void }
    def report_group_drift(family)
      return if family.in_declared_group?

      line(false, "declared in group `#{T.must(family.role.group).name}`, not `#{family.group_name}` — #{remedy(family)} places the slots")
    end

    # --- reach ---------------------------------------------------------------

    # The family's reach fact, or why there is none: GitHub unreachable,
    # every slot lost, an org slot no group lists. An org family whose
    # role at hand carries no group contract — known by its pool alone,
    # or matched to a reference — has its reach read, not held against
    # anything.
    #
    # @param family [Dev::RunnerFamily]
    sig { params(family: RunnerFamily).void }
    def report_reach(family)
      first = family.first_listed
      if first.nil?
        error = family.query_error
        if error
          unknown("reach: cannot tell — #{error}")
        else
          line(false, "reach: none — GitHub lists no slot of this family (stale enrollments; #{remedy(family)})")
        end
        return
      end

      fact = reach_fact(family, T.must(first.runner))
      if fact.nil?
        line(false, "reach: none — no org group at #{family.org} lists #{first.enrollment.name} (#{remedy(family)})")
        return
      end

      @reaches[family] = fact.observed
      render_reach(fact, family)
    rescue RunnerRegistry::QueryError => e
      unknown("reach: cannot tell — #{e.message}")
    end

    # GitHub's reach for the family held against the role's — unverified
    # for an org family whose role at hand obliges nothing of an org pool
    # (#org_contract_absent?). nil when an org slot sits in no group
    # (nothing fixes its reach).
    #
    # @param family [Dev::RunnerFamily]
    # @param runner [Dev::RunnerRegistry::Runner] the first listed slot's record
    # @return [Dev::ReachFact, nil]
    # @raise [RunnerRegistry::QueryError]
    sig { params(family: RunnerFamily, runner: RunnerRegistry::Runner).returns(T.nilable(ReachFact)) }
    def reach_fact(family, runner)
      labels = Set.new(runner.custom_labels)
      unless family.org_scoped?
        observed = Reach.new(repos: Set[family.scope], workflows: Reach::ANY, labels: labels)
        target = Reach::Target.new(repo: family.scope, public: @registry.repository(family.scope).public?, org_scoped: false)
        return compare_reach(family.role, target, observed, ReachFact::RepoRegistration.new(repo: family.scope))
      end

      group = group_for_reach(family.scope, runner.id)
      return nil if group.nil?

      repos = group.selected? ? Set.new(@registry.group_repositories(org: family.scope, group_id: group.id).map(&:full_name)) : Reach::ALL
      workflows = group.restricted_to_workflows ? Set.new(group.selected_workflows) : Reach::ANY
      observed = Reach.new(repos: repos, workflows: workflows, labels: labels)
      placement = ReachFact::GroupPlacement.new(group: group)
      return ReachFact.unverified(observed: observed, fixed_by: placement) if org_contract_absent?(family.role)

      target = Reach::Target.new(repo: org_target_repo(family, observed), public: false, org_scoped: true)
      compare_reach(family.role, target, observed, placement)
    end

    # Whether the role an org family was matched to says nothing of what
    # an org pool must reach: a role known by its pool alone (no
    # declaration at hand, no address on the slots' records), or a lane's
    # borrowed shape, bound with no group
    # (RunnerRole::Declaration#as_referenced), which the declaring
    # project's org family shares labels with. Held against either, the
    # family would be judged by a repo-scoped expectation it never had;
    # the declaration read at the role's address — what the CLI binds a
    # reference or a recorded address to — holds it against the group
    # contract, and the `?` line names the register that records it.
    #
    # @param role [Dev::RunnerRole]
    # @return [Boolean]
    sig { params(role: RunnerRole).returns(T::Boolean) }
    def org_contract_absent?(role)
      role.pooled? || role.referenced?
    end

    # The role's expectation for the target against GitHub's reach — or
    # the role's refusal of the target, as a fact of its own.
    #
    # @param role [Dev::RunnerRole]
    # @param target [Dev::Reach::Target]
    # @param observed [Dev::Reach]
    # @param fixed_by [ReachFact::RepoRegistration, ReachFact::GroupPlacement]
    # @return [Dev::ReachFact]
    sig { params(role: RunnerRole, target: Reach::Target, observed: Reach, fixed_by: ReachFact::Provenance).returns(ReachFact) }
    def compare_reach(role, target, observed, fixed_by)
      ReachFact.compare(expected: role.expected_reach(target), observed: observed, fixed_by: fixed_by)
    rescue Reach::ExposedError => e
      ReachFact.exposed(exposure: e.message, observed: observed, fixed_by: fixed_by)
    end

    # The repo an org family's expectation is phrased for. An org
    # registration ran from one or more checkouts nothing recorded, and a
    # role's expectation names the target only to say *a selection* —
    # ReachFact compares that clause by shape — so any admitted repo
    # stands in: this checkout's when it is one, else the first selected,
    # else the org (an open group names no repo at all).
    #
    # @param family [Dev::RunnerFamily]
    # @param observed [Dev::Reach]
    # @return [String]
    sig { params(family: RunnerFamily, observed: Reach).returns(String) }
    def org_target_repo(family, observed)
      repo = @repo
      return repo if repo && observed.admits?(repo)

      selected = observed.open? ? [] : T.cast(observed.repos, T::Set[String]).to_a
      selected.first || family.org
    end

    # The fact's three clauses — the first on the glyph line, the rest
    # under the hanging indent — each naming what the role expects where
    # it drifts, then the mechanism and remedy as evidence under a ✗. An
    # unverified fact reads `{{?}}`: the clauses as GitHub has them, why
    # nothing at hand judges them, and where the declaration that could is.
    #
    # @param fact [Dev::ReachFact]
    # @param family [Dev::RunnerFamily]
    sig { params(fact: ReachFact, family: RunnerFamily).void }
    def render_reach(fact, family)
      drift = fact.drift
      expected = fact.expected
      role = family.role.name
      from = "jobs from #{repos_clause(fact.observed, family)}"
      from += " — the #{role} role expects #{expected.open? ? "every repo" : "a selection"}" if expected && drift.include?(:repos)
      if fact.unverified?
        unknown("reach: #{from} — unverified: #{unverified_reason(family)}")
      else
        line(fact.ok?, "reach: #{from}")
      end

      via = "via #{workflows_clause(fact.observed.workflows)}"
      via += " — the #{role} role expects #{workflows_clause(expected.workflows)}" if expected && drift.include?(:workflows)
      clause(via)

      runs_on = "runs-on #{labels_clause(fact.observed.labels)}"
      runs_on += " — the #{role} role expects #{labels_clause(expected.labels)}" if expected && drift.include?(:labels)
      clause(runs_on)

      exposure = fact.exposure
      clause("exposed: #{exposure}") if exposure
      return if fact.ok? || fact.unverified?

      # The exposure sentence carries its own advice; a drift gets the
      # register run that converges it.
      cause = "cause: #{fact.fixed_by.evidence}"
      cause += " — #{remedy(family)}" unless drift.empty?
      clause(cause)
    end

    # Why an org family's reach went unjudged (#org_contract_absent?), and
    # the register that lets it be: a pooled role is named for its group,
    # so the group is what no declaration at hand covers — its slots'
    # records name no role address, and a register by address records
    # one; a referenced role is at hand as a repo lane's shape, not the
    # org pool's contract, which is read at the role's address.
    #
    # @param family [Dev::RunnerFamily] an org family of a pooled or referenced role
    # @return [String]
    sig { params(family: RunnerFamily).returns(String) }
    def unverified_reason(family)
      role = family.role
      if role.referenced?
        "the #{role.name} role is at hand as a lane's shape, and an org family is held against the declaring project's " \
          "declaration, read at its address (#{remedy(family)} records it)"
      else
        "no declaration of a role in group `#{role.name}` at hand, and the slots' records name no role address (#{remedy(family)})"
      end
    end

    # @param observed [Dev::Reach]
    # @param family [Dev::RunnerFamily]
    # @return [String] "every d3mlabs repo", "no repo", or the selection, this checkout's repo bold
    sig { params(observed: Reach, family: RunnerFamily).returns(String) }
    def repos_clause(observed, family)
      return "every #{family.org} repo" if observed.open?

      repos = T.cast(observed.repos, T::Set[String]).sort
      return "no repo" if repos.empty?

      repos.map { |name| name.casecmp?(@repo.to_s) ? "{{bold:#{name}}}" : name }.join(", ")
    end

    # @param workflows [Symbol, Set<String>]
    # @return [String] "any workflow", "the group's pins", "no workflow", or the pins, `only`
    sig { params(workflows: T.any(Symbol, T::Set[String])).returns(String) }
    def workflows_clause(workflows)
      return "any workflow" if workflows == Reach::ANY
      # simplecov:disable — a deferred clause never drifts (ReachFact#drift), so it is never printed as an expectation; the
      # line keeps the clause total.
      return "whatever the group pins" if workflows == Reach::GROUPS
      # simplecov:enable

      pins = T.cast(workflows, T::Set[String])
      return "no workflow (restricted to none)" if pins.empty?

      "#{pins.map { |workflow| short_workflow(workflow) }.join(", ")} only"
    end

    # `owner/repo/.github/workflows/<file>@refs/tags/<tag>` (or
    # `@refs/heads/<branch>`) as `owner/repo/<file>@<tag>`: the parts
    # GitHub's spelling fixes dropped, the rest kept.
    #
    # @param workflow [String]
    # @return [String]
    sig { params(workflow: String).returns(String) }
    def short_workflow(workflow)
      path, ref = workflow.split("@", 2)
      short = path.to_s.sub("/.github/workflows/", "/")
      ref ? "#{short}@#{ref.delete_prefix("refs/heads/").delete_prefix("refs/tags/")}" : short
    end

    # @param labels [Set<String>]
    # @return [String]
    sig { params(labels: T::Set[String]).returns(String) }
    def labels_clause(labels)
      labels.empty? ? "no label" : labels.to_a.join(" | ")
    end

    # The register run that converges the family. A family that keeps its
    # registration record names that run, the role by its address and
    # from where (SlotRegistration#remedy). Without one, the run is inferred from
    # the role and the scope, from any directory: a declared role by its
    # address — its scope is the declaration's, so no `--org`; `--repo`
    # when the family is a lane at a repo other than the declaring one —
    # a role known by its pool or by a lane's shape alone by the address
    # the reader has to supply, a build host by its repo, or by its
    # labels and group at the org (a human's pool; the labels left to
    # fill when GitHub no longer has them).
    #
    # @param family [Dev::RunnerFamily]
    # @return [String]
    sig { params(family: RunnerFamily).returns(String) }
    def remedy(family)
      registration = family.registration
      return register_remedy(registration) if registration

      role = family.role
      address = role.address
      if address
        flags = ["--role #{address}"]
        flags << "--repo #{family.scope}" if !family.org_scoped? && !family.scope.casecmp?(address.repo)
        return "re-run `#{REGISTER} #{flags.join(" ")}`"
      end
      return "re-run `#{REGISTER} --role owner/repo:#{role.name}` with the role's address" if role.referenced?
      if role.pooled?
        return "re-run `#{REGISTER} --role owner/repo:<name>` with the address of the role declared in group `#{role.name}`"
      end
      return "re-run `#{REGISTER} --repo #{family.scope}`" unless family.org_scoped?

      group = role.group
      labels = role.labels.empty? ? "<labels>" : role.labels.join(",")
      "re-run `#{REGISTER} --org --labels #{labels}#{" --group #{group.name}" if group}`"
    end

    # --- slots ---------------------------------------------------------------

    # Each slot's facts folded: slots whose facts read the same share one
    # row keyed by their ordinals (`slots 1–3: <names> · <dirs>`), the
    # names and dirs collapsed to their shape when uniform; a slot that
    # deviates is its own row, its remedy naming its slot id. When every
    # slot is red the family adds the one command that retires it whole
    # — a red slot is as likely a slot to retire as one to repair, and
    # the family's id is the argument.
    #
    # @param family [Dev::RunnerFamily]
    sig { params(family: RunnerFamily).void }
    def report_slots(family)
      verdicts = family.slots.group_by { |slot| slot_verdict(slot, family) }
      verdicts.each do |(ok, text), slots|
        case ok
        when true then line(true, "#{slot_row(slots)} — #{text}")
        when false then line(false, "#{slot_row(slots)} — #{text} (#{slot_remedy(slots, family)})")
        else unknown("#{slot_row(slots)} — #{text}")
        end
      end
      return unless verdicts.keys.all? { |ok, _text| ok == false }

      @ui.note("#{FACT_INDENT}every slot red — `dev runner unregister #{family.id}` retires the family")
    end

    # A red slot row's remedy: register repairs — the recorded run when
    # a slot keeps one, else the family's inferred run (#remedy) —
    # unregister with the slot's id retires. Several slots folded into
    # one row each get their own unregister.
    #
    # @param slots [Array<Dev::RunnerFamily::Slot>] the red slots of one row
    # @param family [Dev::RunnerFamily] theirs
    # @return [String]
    sig { params(slots: T::Array[RunnerFamily::Slot], family: RunnerFamily).returns(String) }
    def slot_remedy(slots, family)
      registration = slots.filter_map(&:registration).first
      repair = registration ? register_remedy(registration) : remedy(family)
      retire = slots.map { |slot| "`dev runner unregister #{family.slot_id(slot)}`" }.join(", ")
      "#{repair} to repair, or #{retire} to retire #{slots.length == 1 ? "it" : "them"}"
    end

    # One slot's facts as a verdict: `[true, …]` when every fact holds,
    # `[false, …]` naming each finding (the remedy is the line's,
    # slot_remedy), `[nil, …]` when GitHub's half could not be read.
    #
    # @param slot [Dev::RunnerFamily::Slot]
    # @param family [Dev::RunnerFamily]
    # @return [Array] the verdict and its text
    sig { params(slot: RunnerFamily::Slot, family: RunnerFamily).returns([T.nilable(T::Boolean), String]) }
    def slot_verdict(slot, family)
      held = []
      findings = []
      unknowns = []
      github_facts(slot, family, held, findings, unknowns)
      enrollment = slot.enrollment
      enrollment.service_installed ? held << "service installed" : findings << "no service installed"
      # A management slot is the operator's on every OS (dev#1208); every
      # other slot is the host rule's user's where there is one.
      runner_user = family.role.management? ? @operator : runner_user_name
      enrollment.owner == runner_user ? held << "runs as #{runner_user}" : findings << "runs as #{enrollment.owner}, not #{runner_user}"
      retired_hook_fact(enrollment, findings)
      job_token_fact(enrollment, findings)
      recorded_address_fact(slot, findings)
      confined_identity_fact(slot, findings)
      confined_user = family.role.confinement.user
      if confined_user
        group = DataRoot::GROUP
        if identity_for(confined_user).work_tree_cooperative?(enrollment.dir)
          held << "_work shared with group #{group}"
        else
          findings << "_work tree not cooperative (group #{group}, setgid)"
        end
      end

      return [false, findings.join("; ")] unless findings.empty?
      return [nil, (held + unknowns).join(" · ")] unless unknowns.empty?

      [true, held.join(" · ")]
    end

    # A job-started hook dev 0.9.x left in the slot's dir is drift: no
    # slot's jobs run a head a hook installed anymore — what a job runs
    # is its checkout's lock, installed by the job's own `dev up` — and
    # the next register removes it (RetiredJobHook). Nothing is held when
    # there is none: that is every slot's steady state.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @param findings [Array<String>] facts that do not hold, appended to
    sig { params(enrollment: RunnerDiscovery::Enrollment, findings: T::Array[String]).void }
    def retired_hook_fact(enrollment, findings)
      return unless RetiredJobHook.present?(enrollment.dir)

      findings << "job-started hook left from dev 0.9.x (#{RetiredJobHook::SCRIPT}) — jobs run the checkout's lock, not a head"
    end

    # A role's record that names no address was written before dev kept
    # one (plans#95): it no longer says which declaration the slot was
    # enrolled against, and lends no role (#roles_at_hand) — drift the
    # recorded run repairs, since register rewrites the record with the
    # address. A build host's record names no role and nothing is missing.
    #
    # @param slot [Dev::RunnerFamily::Slot]
    # @param findings [Array<String>] facts that do not hold, appended to
    sig { params(slot: RunnerFamily::Slot, findings: T::Array[String]).void }
    def recorded_address_fact(slot, findings)
      registration = slot.registration
      return unless registration&.role_without_address?

      findings << "record names role #{registration.role} but no address (registered before dev kept one; the slot is held against no declaration)"
    end

    # The confined identity is one name on every host
    # (RunnerRole::Confinement::USER): a slot's record naming another was
    # written by a register that let the host name it, and the slot's
    # service env spawns the work step as that user — drift the next
    # register rewrites, record and env both.
    #
    # @param slot [Dev::RunnerFamily::Slot]
    # @param findings [Array<String>] facts that do not hold, appended to
    sig { params(slot: RunnerFamily::Slot, findings: T::Array[String]).void }
    def confined_identity_fact(slot, findings)
      recorded = slot.confined_as
      return if recorded.nil? || recorded == RunnerRole::Confinement::USER

      findings << "record names #{recorded} as the confined identity, not #{RunnerRole::Confinement::USER}"
    end

    # On a host whose enrollments are the operator's own (no runner user:
    # a Mac), a slot's jobs fetch with `GH_TOKEN` in its `.env`
    # (JobGhToken) — the keychain login is unreadable from the service.
    # A slot without it is drift register repairs. On the Linux rule the
    # runner user's own login is the credential and nothing is read here.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @param findings [Array<String>] facts that do not hold, appended to
    sig { params(enrollment: RunnerDiscovery::Enrollment, findings: T::Array[String]).void }
    def job_token_fact(enrollment, findings)
      return if @host_identity
      return if JobGhToken.present?(enrollment.dir)

      findings << "jobs have no gh credential (no #{JobGhToken::KEY} in #{JobGhToken::ENV_FILE}; the keychain login is unreadable from the service)"
    end

    # What GitHub says of the slot: online, and labels as the role's. A
    # runner GitHub lists offline while this dir holds its enrollment
    # means nothing is running the registration (a stopped service, or a
    # dir `--replace` superseded); one GitHub has lost is a stale dir.
    #
    # @param slot [Dev::RunnerFamily::Slot]
    # @param family [Dev::RunnerFamily]
    # @param held [Array<String>] facts that hold, appended to
    # @param findings [Array<String>] facts that do not, appended to
    # @param unknowns [Array<String>] facts GitHub could not answer, appended to
    sig do
      params(slot: RunnerFamily::Slot, family: RunnerFamily, held: T::Array[String], findings: T::Array[String], unknowns: T::Array[String]).void
    end
    def github_facts(slot, family, held, findings, unknowns)
      runner = slot.runner
      if runner.nil?
        error = slot.query_error
        error ? unknowns << "GitHub unreachable (#{error})" : findings << "gone on GitHub — stale enrollment"
        return
      end

      runner.online? ? held << "online" : findings << "offline on GitHub — the registration is not being run"
      expected = Set.new(family.role.labels)
      return if Set.new(runner.custom_labels) == expected

      findings << "labels #{labels_clause(Set.new(runner.custom_labels))}, not the role's #{labels_clause(expected)}"
    end

    # A row's key and its evidence: the slots' ordinals (`slot 2`, `slots
    # 1–3`, `slots 1, 3`), then their names and their dirs — each
    # collapsed to its shape (`box-agent[-<n>]`, `~/actions-runner-agent[-<n>]`)
    # when the slots are one base's and listed one by one otherwise.
    #
    # @param slots [Array<Dev::RunnerFamily::Slot>] in slot order
    # @return [String]
    sig { params(slots: T::Array[RunnerFamily::Slot]).returns(String) }
    def slot_row(slots)
      ordinals = slots.map(&:number)
      key = if ordinals.length == 1
        "slot #{ordinals.first}"
      elsif ordinals.each_cons(2).all? { |pair| pair.fetch(1) == pair.fetch(0) + 1 }
        "slots #{ordinals.first}–#{ordinals.last}"
      else
        "slots #{ordinals.join(", ")}"
      end
      names = collapsed_shape(slots.map { |slot| slot.enrollment.name }, ordinals)
      dirs = collapsed_shape(slots.map { |slot| slot.enrollment.display_dir }, ordinals)
      "#{key}: #{names} · #{dirs}"
    end

    # Several names of one base folded to their shape — `base[-<n>]`
    # when slot 1 is among them, `base-<n>` when not — or listed when
    # they are not one base's (RunnerSlots' rule: slot 1 bare, slot n
    # `-<n>`); one name as it is.
    #
    # @param names [Array<String>] runner names or dirs
    # @param ordinals [Array<Integer>] the slots', in the same order
    # @return [String]
    sig { params(names: T::Array[String], ordinals: T::Array[Integer]).returns(String) }
    def collapsed_shape(names, ordinals)
      return T.must(names.first) if names.length == 1

      base = RunnerSlots.base_of(T.must(names.first))
      shaped = names.zip(ordinals).all? do |name, ordinal|
        ordinal == 1 ? name == base : name == "#{base}-#{ordinal}"
      end
      return names.join(", ") unless shaped

      ordinals.include?(1) ? "#{base}[-<n>]" : "#{base}-<n>"
    end

    # --- orphaned runner dirs ----------------------------------------------

    # Every runner dir no family names (RunnerDiscovery#orphans): what
    # `unregister` leaves once its family is gone, or a dir a rename or a
    # `--replace` superseded. Each is a red fact with its size and the
    # two things an operator does with one: delete it — as its owner,
    # or as root when a file in it is another owner's (a build that ran
    # in a container writes as another uid, and the owner's `rm -rf`
    # stops there; RunnerTeardown's rule) — or re-enroll it in place
    # with `register --dir`, which keeps its `_work`. Sized as its owner
    # — the operator's own dir bare, the runner user's through the probe
    # seam — and `{{?}}` when that account cannot read it. Not a job's
    # posture (`--check` skips it): nothing runs on a dir nothing is
    # enrolled in.
    sig { void }
    def report_orphans
      @discovery.orphans.each do |orphan|
        delete = if foreign_files?(orphan)
          "sudo rm -rf #{orphan.dir}, files of another owner in it"
        elsif orphan.owner == @operator
          "rm -rf #{orphan.dir}"
        else
          "sudo -u #{orphan.owner} rm -rf #{orphan.dir}"
        end
        remedy = "delete it (`#{delete}`), or `#{REGISTER} --dir #{orphan.dir} …` re-enrolls it in place, its #{RunnerWorkTree::DIR_NAME} kept"
        what = "orphaned runner dir #{orphan.display_dir}"
        size = orphan_size(orphan)
        if size
          line(false, "#{what} (#{size}): binaries and no enrollment, named by no family — #{remedy}")
        else
          unknown("#{what} (size: cannot tell as #{@operator}): binaries and no enrollment, named by no family — #{remedy}")
        end
      end
    end

    # The dir's size as a report reads it (`1.3 GiB`), asked of du as the
    # dir's owner: bare for the operator's own, as the runner user for
    # its own when that probe can be made; nil for a dir neither account
    # can size.
    #
    # @param orphan [Dev::RunnerDiscovery::OrphanedDir]
    # @return [String, nil]
    sig { params(orphan: RunnerDiscovery::OrphanedDir).returns(T.nilable(String)) }
    def orphan_size(orphan)
      out = as_owner(orphan, [*DiskUsage::SIZE_ARGV, orphan.dir])
      return nil if out.nil?

      bytes = DiskUsage.parse_size(out)
      bytes.nil? ? nil : Lifecycle::ByteSize.new(bytes: bytes).approximate
    end

    # Whether the dir holds a file of another owner, asked of `find` as
    # the owner (RunnerTeardown.foreign_files_argv): any path printed is
    # one. A dir the owner's account cannot be asked about reads as the
    # owner's own — the remedy is a hint, and unregister reads the fact
    # itself before it removes anything.
    #
    # @param orphan [Dev::RunnerDiscovery::OrphanedDir]
    # @return [Boolean]
    sig { params(orphan: RunnerDiscovery::OrphanedDir).returns(T::Boolean) }
    def foreign_files?(orphan)
      out = as_owner(orphan, RunnerTeardown.foreign_files_argv(orphan.dir, orphan.owner))
      !out.nil? && !out.strip.empty?
    end

    # A probe of the dir made as its owner: bare for the operator's own,
    # through the runner-user seam for its own when that probe can be
    # made; nil for a dir neither account can be asked about.
    #
    # @param orphan [Dev::RunnerDiscovery::OrphanedDir]
    # @param argv [Array<String>]
    # @return [String, nil] the probe's stdout
    sig { params(orphan: RunnerDiscovery::OrphanedDir, argv: T::Array[String]).returns(T.nilable(String)) }
    def as_owner(orphan, argv)
      if orphan.owner == @operator
        @executor.capture(*argv)
      elsif orphan.owner == runner_user_name && runner_user_reachable?
        @executor.capture(*as_runner_user(*T.unsafe(argv)))
      end
    end

    # --- access: this checkout's, to each pool ---------------------------------

    # Whether this checkout's repo may send jobs to an org family's pool:
    # the group selects it, or is open to every repo of the org. A fact
    # of the repo's, apart from the reach (register's): `dev runner
    # grant` is its remedy — by the role's address when the role is
    # declared, by the group's name when the family is known by its pool
    # alone. Nothing outside a checkout, for a repo-scoped family (the
    # reach line names the one repo it is for), for a repo of another org
    # (an org's groups select the org's own repos), or when the reach
    # could not be read (its `?` line says why).
    #
    # @param family [Dev::RunnerFamily]
    sig { params(family: RunnerFamily).void }
    def report_admission(family)
      repo = @repo
      observed = @reaches[family]
      return unless repo && observed && family.org_scoped? && in_org?(repo, family.org)

      group = T.must(family.group_name)
      if observed.open?
        line(true, "granted: group `#{group}` is open to every #{family.org} repo, {{bold:#{repo}}} among them")
      elsif observed.admits?(repo)
        line(true, "granted: {{bold:#{repo}}} is selected into group `#{group}`")
      else
        line(false, "not granted: #{repo} is not selected into group `#{group}` — #{grant_remedy(repo, family.role, T.must(family.id.group_prefix))}")
      end
    end

    # The grant that admits the repo to a pool: by the role's address
    # when it has one, else by the group's id (`<org>:<group>`).
    #
    # @param repo [String] "owner/repo"
    # @param role [Dev::RunnerRole] the pool's role
    # @param group_id [Dev::RunnerFamily::Id] the group's prefix
    # @return [String]
    sig { params(repo: String, role: RunnerRole, group_id: RunnerFamily::Id).returns(String) }
    def grant_remedy(repo, role, group_id)
      address = role.address
      "`#{GRANT} #{repo} #{address ? "--role #{address}" : group_id}` admits it"
    end

    # Whether the repo is the org's: the only repos a group of the org
    # can select, or open to.
    #
    # @param repo [String] "owner/repo"
    # @param org [String]
    # @return [Boolean]
    sig { params(repo: String, org: String).returns(T::Boolean) }
    def in_org?(repo, org)
      repo.split("/").first.to_s.casecmp?(org)
    end

    # --- the footer: what this checkout reaches ---------------------------

    # In a checkout: the roles the repo's jobs reach — families on this
    # host whose reach admits the repo, and roles the checkout demands
    # (its dev.yml's roles at hand) that no family here holds, read from
    # their pools at GitHub (#report_demanded_role) — then the `reaches:`
    # footer. A demanded role nothing reaches is named there with its
    # verb (a family's here, the one its frame gave; else the pool's),
    # one whose reach could not be read as unverified; a checkout
    # demanding none that nothing here reaches is a ✗ naming how a build
    # host is enrolled. Nothing outside a checkout.
    #
    # @param families [Array<Dev::RunnerFamily>]
    sig { params(families: T::Array[RunnerFamily]).void }
    def report_invocation(families)
      repo = @repo
      return unless repo

      reached = families.select { |family| reaches?(family, repo) }.map { |family| family.role.name }.uniq
      missing = {}
      unverified = []
      @roles.each_value do |role|
        next if reached.include?(role.name)

        held = families.select { |family| family.role.name == role.name }
        admission = held.empty? ? report_demanded_role(role, repo) : held_admission(held, role, repo)
        if admission.reached
          reached << role.name
        elsif (remedy = admission.remedy)
          missing[role.name] = remedy
        else
          unverified << role.name
        end
      end
      if reached.empty? && missing.empty? && unverified.empty?
        line(false, "this checkout (#{repo}) reaches no family — `#{REGISTER} --repo #{repo}` enrolls its build host on this host")
        return
      end

      footer = reached.empty? ? "this checkout (#{repo}) reaches no family" : "this checkout (#{repo}) reaches: #{reached.join(", ")}"
      footer += " — not #{missing.map { |name, remedy| "#{name} (#{remedy})" }.join(", ")}" unless missing.empty?
      footer += " — #{unverified.join(", ")} unverified" unless unverified.empty?
      @ui.note(footer)
    end

    # Whether a family on this host takes the repo's jobs: its reach
    # admits the repo — an org group's selection or openness counting for
    # the org's own repos alone, a repo registration for its repo.
    #
    # @param family [Dev::RunnerFamily]
    # @param repo [String] "owner/repo"
    # @return [Boolean]
    sig { params(family: RunnerFamily, repo: String).returns(T::Boolean) }
    def reaches?(family, repo)
      observed = @reaches[family]
      return false unless observed
      return observed.admits?(repo) unless family.org_scoped?

      in_org?(repo, family.org) && observed.admits?(repo)
    end

    # A role the checkout demands that families on this host hold without
    # reaching the repo: their frames already said why, so the footer
    # repeats that verb — the grant, for an org family of the repo's org;
    # else a register of a lane for the repo. Unverified when no family's
    # reach was read.
    #
    # @param families [Array<Dev::RunnerFamily>] this host's families of the role, at least one
    # @param role [Dev::RunnerRole] the role
    # @param repo [String] "owner/repo"
    # @return [Admission]
    sig { params(families: T::Array[RunnerFamily], role: RunnerRole, repo: String).returns(Admission) }
    def held_admission(families, role, repo)
      family = families.find { |candidate| @reaches[candidate] }
      return Admission::UNVERIFIED unless family
      return Admission.missing(enroll_remedy(role, repo)) unless family.org_scoped? && in_org?(repo, family.org)

      Admission.missing(grant_remedy(repo, role, T.must(family.id.group_prefix)))
    end

    # The register that enrolls slots of a role for the repo: by the
    # role's address, with `--repo` when the repo is not the declaring
    # project's own.
    #
    # @param role [Dev::RunnerRole]
    # @param repo [String] "owner/repo"
    # @return [String]
    sig { params(role: RunnerRole, repo: String).returns(String) }
    def enroll_remedy(role, repo)
      address = role.address
      return "`#{REGISTER} --role owner/repo:#{role.name}` enrolls slots of it by its address" unless address

      "`#{REGISTER} --role #{address}#{" --repo #{repo}" unless repo.casecmp?(address.repo)}` enrolls slots of it"
    end

    # A role the checkout demands that no family on this host holds:
    # whether the repo is granted its pool, asked of GitHub — the pool's
    # slots may be on another host, so the grant is a fact here too. A
    # role without a group has no pool, and the repo reaches it only
    # through slots of its own; a pool at another org's never admits the
    # repo, and a lane is the way; a pool the org has not got is its
    # owner's to make — the fleet's, which pins it. The line is the fact;
    # the return is what the footer repeats.
    #
    # @param role [Dev::RunnerRole] a role at hand
    # @param repo [String] "owner/repo"
    # @return [Admission]
    sig { params(role: RunnerRole, repo: String).returns(Admission) }
    def report_demanded_role(role, repo)
      enroll = enroll_remedy(role, repo)
      address = role.address
      contract = role.group
      if address.nil? || contract.nil?
        line(false, "#{role.name}: no slot of it on this host — #{enroll}")
        return Admission.missing(enroll)
      end
      unless in_org?(repo, address.org)
        line(false, "#{role.name}: the pool `#{contract.name}` is #{address.org}'s and #{repo} is not — #{enroll}")
        return Admission.missing(enroll)
      end

      group = @registry.group(org: address.org, name: contract.name)
      if group.nil?
        make = "the pool is its owner's to make (the fleet's pools file pins it, plans#105), then `#{REGISTER} --role #{address}` on a host admits #{address.repo}"
        make += " and `#{GRANT} #{repo} --role #{address}` this checkout" unless repo.casecmp?(address.repo)
        line(false, "#{role.name}: no runner group `#{contract.name}` at #{address.org} — #{make}")
        return Admission.missing(make)
      end
      if !group.selected?
        line(true, "#{role.name}: group `#{group.name}` at #{address.org} is open to every #{address.org} repo, {{bold:#{repo}}} among them (no slot of it on this host)")
      elsif @registry.group_repositories(org: address.org, group_id: group.id).any? { |selected| selected.full_name.casecmp?(repo) }
        line(true, "#{role.name}: {{bold:#{repo}}} is selected into group `#{group.name}` at #{address.org} (no slot of it on this host)")
      else
        grant = grant_remedy(repo, role, RunnerFamily::Id.new(scope: address.org, group: group.name))
        line(false, "#{role.name}: #{repo} is not selected into group `#{group.name}` at #{address.org} — #{grant}")
        return Admission.missing(grant)
      end
      Admission::REACHED
    rescue RunnerRegistry::QueryError => e
      unknown("#{role.name}: cannot tell whether #{repo} is granted its pool — #{e.message}")
      Admission::UNVERIFIED
    end

    # --- the host ------------------------------------------------------------

    # The host's frame — titled `host: jpd-mbp (hostname Mac) · os:
    # darwin · service: launchd` on a host a fleet named (#host_title),
    # every value named as the family titles name theirs: the Linux host
    # rule's identity and what it can read, the fleets the host joined
    # and the operator's edge they need, each job identity the host
    # carries, the WSL runner host inside a distro, the tooling.
    #
    # @param families [Array<Dev::RunnerFamily>]
    sig { params(families: T::Array[RunnerFamily]).void }
    def report_host(families)
      manager = SERVICE_MANAGERS.fetch(@host_os, "no service manager")
      records = @host_records.all
      @ui.frame("#{host_title(records)} · os: #{@host_os} · service: #{manager}") do
        report_host_reach if report_host_identity
        fleet_membership_facts(records, families)
        job_identity_facts(families)
        wsl = @wsl_runner_host
        wsl_runner_host_facts(wsl) if wsl
        host_tooling_fact
      end
    end

    # How the host is named: by its fleet record (dev#1208) with the
    # hostname beside it — `host: jpd-mbp (hostname Mac)` — one record's
    # name when the host joined one fleet, each fleet's when it joined
    # several; by its hostname alone, said to be in no fleet, otherwise.
    #
    # @param records [Array<Dev::Fleet::HostRecord>]
    # @return [String]
    sig { params(records: T::Array[Fleet::HostRecord]).returns(String) }
    def host_title(records)
      return "host: #{@host} — joined to no fleet" if records.empty?

      names = records.map(&:name).uniq
      named = names.length == 1 ? names.first.to_s : records.map { |record| "#{record.name} in #{record.fleet}" }.join(", ")
      "host: #{named} (hostname #{@host})"
    end

    # Per fleet the host joined: its management slot enrolled here, or the
    # fleet left (`unregister` removed the slot; the record stays to say
    # so) — and on Linux the operator's sudoers edge, the one fact a
    # fleet's `apply` from the slot's service needs of the host rule.
    #
    # @param records [Array<Dev::Fleet::HostRecord>]
    # @param families [Array<Dev::RunnerFamily>]
    sig { params(records: T::Array[Fleet::HostRecord], families: T::Array[RunnerFamily]).void }
    def fleet_membership_facts(records, families)
      return if records.empty?

      records.each do |record|
        management = Fleet::Management.new(fleet: record.fleet)
        if families.any? { |family| family.id == management.id }
          line(true, "joined #{record.fleet} as #{record.name} (management slot #{management.slot_id}, registration #{record.registration_id})")
        else
          line(false, "left #{record.fleet}: no management slot #{management.slot_id} here, joined as #{record.name} " \
            "(registration #{record.registration_id}) — `#{management.join_command} --as #{record.name}` rejoins")
        end
      end
      operator_edge_fact
    end

    # The operator's sudoers edge (OperatorEdge), read back whole: `cat`
    # of the drop-in as root is one of the edge's own commands, so the
    # probe passes exactly when the edge is there. Nothing off Linux.
    sig { void }
    def operator_edge_fact
      identity = @host_identity
      return unless identity

      edge = @operator_edge_factory.call(identity)
      if edge.converged?(@executor.capture(*edge.probe_argv))
        line(true, "#{@operator}'s sudoers edge on dev's root steps (#{OperatorEdge::PATH})")
      else
        line(false, "#{@operator}'s sudoers edge missing or stale (#{OperatorEdge::PATH}) — the fleet's apply cannot run `dev runner up`'s " \
          "root steps from the management slot's service; `dev runner up` rewrites it")
      end
    end

    # The host identity: the runner user, its gh login, its token's expiry.
    #
    # The login lives in the runner user's gh config, which the operator
    # cannot read (its home is traversable, not listable — gh's own
    # default), so every fact about it is asked *as* the runner user
    # (RunnerUser#probe_argv). Status never prompts (`-n`, like the
    # sudoers-edge probes): when sudo refuses the operator the login is
    # unknown, not absent — a `{{?}}` with the command that can tell, never
    # the login remedy, which would overwrite a working login if
    # taken. Nothing without a host rule (a Mac).
    #
    # @return [Boolean] whether the identity has a gh login to probe with
    sig { returns(T::Boolean) }
    def report_host_identity
      identity = @host_identity
      return false unless identity

      unless @executor.quiet?("id", "-u", identity.name)
        line(false, "runner user #{identity.name} missing (#{host_remedy})")
        return false
      end
      line(true, "runner user #{identity.name} exists")
      report_toolchain(identity)
      unless runner_user_reachable?
        unknown("gh login: cannot tell as #{@operator} (sudo as #{identity.name} needs a password here) — " \
                "check with `#{identity.status_command}`")
        return false
      end
      unless @executor.quiet?(*gh_as_runner_user("auth", "status"))
        line(false, "no gh login — `#{identity.login_command}`")
        return false
      end

      login = @executor.capture(*gh_as_runner_user("api", "user", "--jq", ".login")).strip
      expires = token_expiry
      if expires.nil?
        line(true, "gh login: #{login} (token does not expire)")
      elsif expires - Date.today > EXPIRY_WARNING_DAYS
        line(true, "gh login: #{login} (token expires #{expires.iso8601})")
      else
        line(false, "gh login: #{login} (token expires #{expires.iso8601} — within #{EXPIRY_WARNING_DAYS} days; " \
                    "renew it, then `#{identity.login_command}`)")
      end
      true
    end

    # Who owns the toolchain: jobs upgrade dev through brew, so
    # the prefix is the runner user's by rule; anyone else's is drift —
    # every job's `brew upgrade` fails, and dev stays where it is. Nothing
    # on a host without brew.
    #
    # @param identity [Dev::RunnerUser]
    # @return [void]
    sig { params(identity: Dev::RunnerUser).void }
    def report_toolchain(identity)
      prefix = identity.toolchain_roots.first
      return unless prefix

      owner = identity.toolchain_owner
      if identity.owns_toolchain?
        line(true, "toolchain: #{prefix} owned by #{identity.name}")
      else
        line(false, "toolchain: #{prefix} owned by #{owner}, not #{identity.name} — jobs cannot upgrade dev (#{host_remedy})")
      end
    end

    # What the identity can read of the checkout's lock (HostReach): one
    # line per target, the grant on each miss. Nothing without a lock.
    sig { void }
    def report_host_reach
      identity = @host_identity
      return unless identity && !@pins.empty?

      reach = @reach_factory.call(identity)
      return unless reach

      misses = reach.check(@pins).to_h { |verdict| [verdict.target.to_s, verdict.grant] }
      HostReach.targets(@pins).each do |target|
        grant = misses[target.to_s]
        if grant
          line(false, "#{identity.name} cannot read #{target} (this checkout's lock) — #{grant}")
        else
          line(true, "#{identity.name} can read #{target} (this checkout's lock)")
        end
      end
    end

    # When the runner user's token expires, from the response header GitHub
    # sets for expiring tokens; nil for one that does not.
    #
    # @return [Date, nil]
    sig { returns(T.nilable(Date)) }
    def token_expiry
      headers = @executor.capture(*gh_as_runner_user("api", "user", "-i"))
      match = EXPIRATION_HEADER.match(headers)
      match && Date.parse(T.must(match[1]))
    end

    # The WSL runner host's facts, re-derived: systemd first (the runner
    # service is a unit of it), then the keepalive: present, holding a
    # session, running, and the verdict — does the distro autostart at
    # logon and stay up. Each line's remedy is `dev runner up`; the keepalive
    # lines are `{{?}}` when this session cannot ask Windows — and the
    # task is named only after that check, since a session without
    # interop (a job under the runner's service) has no distro name to
    # build it from either.
    #
    # @param wsl [Dev::WslRunnerHost]
    sig { params(wsl: WslRunnerHost).void }
    def wsl_runner_host_facts(wsl)
      status = wsl.status
      report_wsl_systemd(status)
      observed = status.keepalive
      if observed.nil?
        unknown("logon keepalive#{wsl_task_name(wsl)}: cannot tell from this session (no WSL interop — a service or an " \
                "ssh login) — run `dev runner status` from a shell opened in the distro on the Windows desktop")
        return
      end

      task = wsl.task
      unless observed.present
        line(false, "logon keepalive task '#{task.name}' missing — #{task.distro} does not start at logon " \
                    "(#{host_remedy})")
        return
      end

      line(true, "logon keepalive task '#{task.name}' registered")
      if task.holds_session?(observed)
        line(true, "keepalive action holds a session (#{task.command})")
      else
        line(false, "keepalive action does not hold a session (#{observed.execute} #{observed.arguments}) — WSL stops " \
                    "#{task.distro} ~20 s after it exits (#{host_remedy})")
      end
      if observed.running
        line(true, "keepalive task running (a held session keeps #{task.distro} up)")
      else
        line(false, "keepalive task not running — #{task.distro} stops when the last shell closes " \
                    "(#{host_remedy}, or `Start-ScheduledTask -TaskName '#{task.name}'`)")
      end
      shortfalls = task.shortfalls(observed)
      if shortfalls.empty?
        line(true, "#{task.distro} autostarts at logon and stays up")
      else
        line(false, "#{task.distro} does not autostart and stay up: #{shortfalls.join("; ")} (#{host_remedy})")
      end
    end

    # The keepalive's name for the unknown line, ` 'Start-WSL-<distro>-Runner'`
    # — or nothing when the session does not name its distro (WSL's /init
    # sets WSL_DISTRO_NAME for a login session, never for a service).
    #
    # @param wsl [Dev::WslRunnerHost]
    # @return [String]
    sig { params(wsl: WslRunnerHost).returns(String) }
    def wsl_task_name(wsl)
      " '#{wsl.task.name}'"
    rescue WslHost::DistroUnknownError
      ""
    end

    # systemd running, or why not: a wsl.conf that enables it awaits a
    # restart; one that does not awaits `dev runner up`.
    #
    # @param status [Dev::WslRunnerHost::Status]
    sig { params(status: WslRunnerHost::Status).void }
    def report_wsl_systemd(status)
      if status.systemd_active
        line(true, "systemd running (the runner service is a systemd unit)")
      elsif status.systemd_configured
        line(false, "systemd enabled in #{WslConf::PATH} but not running — `wsl --shutdown` from Windows, then start the distro")
      else
        line(false, "systemd not enabled in #{WslConf::PATH} — the runner service cannot be installed (#{host_remedy})")
      end
    end

    # The user every slot is expected to run as, and the sudoers grantor
    # of every job identity: the host rule's user on Linux, the operator
    # on a Mac (the runner service is a per-user LaunchAgent).
    #
    # @return [String]
    sig { returns(String) }
    def runner_user_name
      @host_identity&.name || @operator
    end

    # The job identity for a user, built once per run.
    #
    # @param user [String]
    # @return [Dev::JobIdentity]
    sig { params(user: String).returns(JobIdentity) }
    def identity_for(user)
      @identities[user] ||= @identity_factory.call(user)
    end

    # Each job identity's facts, its inspection asked one by one: the
    # user, the group memberships, the sudoers edge (and that no brew
    # edge sits beside it), the data root's cooperative shape, brew's lock
    # dir, and the engine where required. The `_work` trees are the
    # slots' own facts, in their family.
    #
    # A host carries the job identity — one name on every host,
    # RunnerRole::Confinement::USER — when a family of a confined role is
    # enrolled on it, or when a confined role is at hand and the user is
    # on the host: `dev runner up` creates that user for the role alone, so
    # its presence says the host was converged for it — what tells under
    # `--check`, where GitHub is not asked and a repo-scoped family's
    # record names no pool. An identity the checkout's container realises
    # has no user to find: its family's record says the role is confined
    # (SlotRegistration#confined_as), which is what enrolls it here.
    # Nothing on any other host.
    #
    # @param families [Array<Dev::RunnerFamily>] this host's families
    sig { params(families: T::Array[RunnerFamily]).void }
    def job_identity_facts(families)
      enrolled = families.any? { |family| family.role.confined? }
      declared = @roles.values.any?(&:confined?)
      return unless enrolled || declared

      user = RunnerRole::Confinement::USER
      exists = @executor.quiet?("id", "-u", user)
      return unless enrolled || exists

      report_job_identity(identity_for(user), exists)
    end

    # One job identity's facts. The user and the edge to it are facts of
    # an identity that is an OS user on the host (JobIdentity#os_user?);
    # for one the checkout's container realises, nothing on the host
    # answers to the name, and the engine line says what it is instead.
    #
    # @param identity [Dev::JobIdentity]
    # @param exists [Boolean] whether its user is on the host
    sig { params(identity: JobIdentity, exists: T::Boolean).void }
    def report_job_identity(identity, exists)
      group = DataRoot::GROUP
      line(exists, "job identity #{identity.user} exists") if identity.os_user?
      identity.group_members.each do |member|
        line(identity.group_member?(member), "#{member} in the #{group} group")
      end
      report_sudoers_edges(identity) if identity.os_user?
      root = identity.data_root
      line(identity.cooperative_dir?(root), "data root #{root} shared with group #{group} (setgid)")
      locks = identity.brew_locks_dir
      if locks
        line(identity.brew_locks_cooperative?,
          "brew lock dir #{locks} shared with group #{group} (setgid, locks inherit the group's write)")
      end
      return unless @container_required

      line(identity.engine_converged?, identity.engine_fact)
    end

    # The sudoers edge and the identity's own rules, read the way a job
    # exercises them rather than stat'd: the drop-in is root-owned 0440,
    # but the runner → identity edge is itself the privilege that lists
    # the identity's rules without a prompt (`-n`, list-only — sudo's
    # listpw is satisfied by any NOPASSWD rule). The edge is the runner
    # user's, so it is probed as the runner user (#as_runner_user): the
    # operator's own `sudo -u <identity>` is a different rule, one no
    # drop-in grants, which passes only on a cached root credential
    # (dev#966). A refusal of the edge probe is the finding, never a
    # prompt, and without that edge the identity's rules cannot be read;
    # an operator sudo will not let act as the runner user cannot tell.
    #
    # @param identity [Dev::JobIdentity]
    sig { params(identity: JobIdentity).void }
    def report_sudoers_edges(identity)
      user = identity.user
      edge = "#{identity.runner_user} → #{user}, #{JobIdentity::EDGE_TAGS.join(":")}"
      unless runner_user_reachable?
        unknown("runner → #{user} sudoers edge: cannot tell as #{@operator} (sudo as #{identity.runner_user} needs a password here) — " \
                "check with `sudo -iu #{identity.runner_user} sudo -n -u #{user} true`")
        return
      end
      unless @executor.quiet?(*as_runner_user("sudo", "-n", "-u", user, "true"))
        line(false, "runner → #{user} sudoers edge missing (#{edge}) — #{user}'s rules cannot be read without it " \
                    "(#{host_remedy})")
        return
      end

      line(true, "runner → #{user} sudoers edge (#{edge})")
      report_brew_edge(identity)
    end

    # No brew edge is the converged state (JobIdentity::NO_BREW_EDGE); a
    # rule in the identity's own `sudo -l` that runs brew as anyone is
    # drift — a drop-in from before the edge was retired — which the next
    # `dev runner up` rewrites away.
    #
    # @param identity [Dev::JobIdentity]
    sig { params(identity: JobIdentity).void }
    def report_brew_edge(identity)
      reason = identity.brew_edge.reason
      granted = brew_rules(identity.user)
      if granted.empty?
        line(true, "no brew edge (#{reason})")
      else
        line(false, "brew edge present — #{identity.user} may run brew as another user (#{granted.join("; ")}): " \
                    "#{reason} (#{host_remedy} to retire it)")
      end
    end

    # The user's sudo rules that run brew, if any — `sudo -l` prints one
    # as `(<owner>) <tags>: <path>`, so a rule is matched on its command's
    # name alone: the owner and the path are whatever the drop-in that
    # wrote it said, a symlink's realpath included.
    #
    # @param user [String]
    # @return [Array<String>]
    sig { params(user: String).returns(T::Array[String]) }
    def brew_rules(user)
      rules = @executor.capture(*as_runner_user("sudo", "-n", "-u", user, "sudo", "-n", "-l"))
      rules.lines.map(&:strip).select { |rule| File.basename(rule.split.last.to_s) == "brew" }
    end

    # `brew bundle check` against the org Brewfile — the same list `dev up`
    # converges; a deploymentless host has nothing to check.
    sig { void }
    def host_tooling_fact
      brewfile = @brewfile_path
      if brewfile.nil? || !File.exist?(brewfile)
        line(true, "no org Brewfile shipped (nothing to check)")
        return
      end

      version = Dev::Version.current
      if @executor.quiet?("brew", "bundle", "check", "--file=#{brewfile}")
        line(true, "host tooling matches #{brewfile} (dev #{version})")
      else
        line(false, "host tooling behind #{brewfile} (dev #{version}) — #{host_tooling_remedy}")
      end
    end

    # The `dev up` that converges the host half: brew is single-owner, so
    # it is the prefix owner's (HostService skips the layer for anyone
    # else). The reader's own on a Mac, on a host not handed over, or in a
    # job that runs as the runner user; as the runner user, outside any
    # checkout, once the prefix is its — spelled with the name the host
    # resolves, not the rule's default.
    #
    # @return [String]
    sig { returns(String) }
    def host_tooling_remedy
      identity = @host_identity
      return "run `dev up`" unless identity && identity.toolchain_owner == identity.name && identity.name != @operator

      "`#{identity.host_up_command}` (outside a checkout)"
    end
  end
end

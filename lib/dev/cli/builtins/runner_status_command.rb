# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/cli/recorded_role_loader"
require "dev/cli/role_address_loader"
require "dev/deps/lockfile_store"
require "dev/lifecycle/project_version"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_host"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/runner_status"
require "dev/runner_user"
require "dev/ui"

module Dev
  module Cli
    module Builtins
      # `dev runner status` — inspect-only: this machine's discovered runner
      # enrollments and their contract facts (see Dev::RunnerStatus). Needs no
      # project (the machine view), but reports the container contract when
      # run inside a project that declares a build container, and holds the
      # slots of the roles that project's dev.yml declares — or references
      # from another project — against those roles. A reference is read at
      # the address it aliases, at the series the checkout's lock pins that
      # project at, and bound as the **declaring project's own role** (its
      # group at its org, its pins at its series): what the org pool is
      # held against, and the pool this repo's access is read from, so
      # status judges both from any directory. Each slot's registration
      # record names the checkout it was registered from and the address
      # its role was read at, and both are read too (RecordedRoleLoader),
      # so the directory status runs from stops mattering. An optional
      # family id — a frame's title, or any prefix of one
      # (RunnerFamily::Id) — narrows the report to what it covers; Tab
      # completes the ids this host's enrollments answer to, offline.
      # `--check` is the host's posture alone, GitHub not asked, exiting
      # 1 on any red fact — what a job runs after `dev up`, naming `dev
      # runner up` as the remedy. A leaf of the `runner` group
      # (RunnerUpCommand, RunnerRegisterCommand, RunnerGrantCommand and
      # RunnerUnregisterCommand are the others).
      class RunnerStatusCommand < BuiltinCommand
        extend T::Sig

        # `--check` and an id ask different questions: the host's posture
        # is the whole host's, a family's frame is GitHub's.
        class CheckWithIdError < ArgumentError; end

        CHECK_FLAG = "--check"

        # Builds the status inspector over the context's Ui; injected for tests.
        StatusFactory = T.type_alias do
          T.proc.params(
            container_required: T::Boolean,
            project_root: T.nilable(Pathname),
            entries: T::Hash[String, Dev::RunnerRole::Entry],
            ui: Dev::Ui,
          ).returns(Dev::RunnerStatus)
        end

        # Resolves a reference to the role it names (the loader closed in).
        ReferenceResolver = T.type_alias { T.proc.params(reference: Dev::RunnerRole::Reference).returns(Dev::RunnerRole) }

        # @param role_address_loader [RoleAddressLoader] reads a referenced role's declaration at its address
        # @param recorded_role_loader [Dev::RunnerStatus::RecordedRoles] reads the roles a slot's recorded checkout declares
        # @param discovery [Dev::RunnerDiscovery] this host's enrollments under the operator's home, for the completions
        # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule's user, whose home the completions also scan; nil off Linux
        # @param runner_status_factory [StatusFactory]
        sig do
          params(
            role_address_loader: RoleAddressLoader,
            recorded_role_loader: Dev::RunnerStatus::RecordedRoles,
            discovery: Dev::RunnerDiscovery,
            runner_user_factory: Dev::RunnerHost::RunnerUserFactory,
            runner_status_factory: StatusFactory,
          ).void
        end
        def initialize(role_address_loader: RoleAddressLoader.new,
                       recorded_role_loader: RecordedRoleLoader.new(role_address_loader: role_address_loader),
                       discovery: Dev::RunnerDiscovery.new,
                       runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) },
                       runner_status_factory: ->(container_required, project_root, entries, ui) {
          # The lock is what the host identity's reach is checked over and
          # what names the series each referenced project is read at, and
          # the checkout's repo is whose access to each org scope's slots is
          # reported and what its declared roles bind to; none of it outside
          # a checkout (an unresolvable checkout is no repo). A reference is
          # read at the address it aliases and bound as the declaring
          # project's own role — the pool's contract, not the lane's shape
          # — the same loader serving the recorded checkouts' references, so
          # one address is one read.
          pins = project_root ? Dev::Deps::LockfileStore.new(dir: project_root).read.pins : []
          repo = project_root ? self.class.current_repo : nil
          resolve = ->(reference) { role_address_loader.load(reference.address_for(pins)).bind }
          roles = self.class.roles_at_hand(entries, project_root: project_root, repo: repo, resolve: resolve)
          Dev::RunnerStatus.new(container_required:, pins:, repo:, roles:, recorded_roles: recorded_role_loader, ui:)
        })
          super()
          @discovery = discovery
          @runner_user_factory = runner_user_factory
          @runner_status_factory = runner_status_factory
        end

        class << self
          extend T::Sig

          # The checkout's repo as GitHub spells it, or nil when gh cannot say
          # (status is inspect-only: an unresolvable checkout is not an error).
          #
          # @return [String, nil]
          sig { returns(T.nilable(String)) }
          def current_repo
            Dev::RunnerSetup.current_repo
          rescue Dev::RunnerSetup::Error
            nil
          end

          # The roles the enclosing checkout lends — the roles its jobs
          # demand: its declarations bound to its repo and its series, and
          # the roles its references name, resolved as the caller says (read
          # at the addresses they alias, as the declaring projects' own);
          # only when the checkout resolves to a repo,
          # since a declared role's pins are spelled with it — none outside
          # one. The slots' recorded checkouts lend theirs beneath these
          # (RecordedRoleLoader).
          #
          # @param entries [Hash{String => Dev::RunnerRole::Entry}] the checkout's dev.yml roles, declared or referenced
          # @param project_root [Pathname, nil] the checkout; nil outside one
          # @param repo [String, nil] the checkout's "owner/repo"; nil when unresolvable
          # @param resolve [Proc] the role a reference names
          # @return [Hash{String => Dev::RunnerRole}]
          # @raise [Dev::RunnerRole::DeclarationError] a declaration pins workflows and the checkout keeps no semver VERSION
          sig do
            params(
              entries: T::Hash[String, Dev::RunnerRole::Entry], project_root: T.nilable(Pathname), repo: T.nilable(String),
              resolve: ReferenceResolver,
            ).returns(T::Hash[String, Dev::RunnerRole])
          end
          def roles_at_hand(entries, project_root:, repo:, resolve:)
            return {} if project_root.nil? || repo.nil?

            version = Dev::Lifecycle::ProjectVersion.declared(project_root)
            entries.transform_values do |entry|
              case entry
              when Dev::RunnerRole::Declaration then entry.bind(repo: repo, version: version)
              else resolve.call(entry)
              end
            end
          end
        end

        # The summary line, then what `--check` is for.
        sig { override.returns(String) }
        def desc
          <<~DESC
            Inspect this host's runner enrollments and their contract facts

            The machine's view, framed by subject: the host, then one frame per role
            family — each slot's reach, online state and labels against what its role
            expects, and for an org pool whether this checkout's repo is granted it —
            then, in a checkout, a line per role its dev.yml demands that no family
            here reaches, the `reaches:` footer, and the posture line. Three facts,
            three verbs: the host is converged (`dev runner up`), slots are enrolled
            in a role at a scope (`dev runner register`), a repo is granted a pool
            (`dev runner grant`). Nothing is recorded; every fact is re-derived from
            the host and GitHub each time, and the remedy is named on each red line
            as one of the three: a slot's names the register run that enrolled it,
            the role by its address, read from the record register keeps beside each
            slot (with the checkout a lane or a build host was registered from, and
            which dev wrote it, when not the one reading it), or — without a record
            — the role's address, `--role owner/repo:name`, from any directory. On the Linux rule the runner user's facts are read as the
            runner user, so status asks your password once (sudo) at a terminal;
            declined, those facts read `?` with the command that can tell.

            A slot is held against the role its record names — the address it was
            registered by, read from the declaring project's dev.yml at the series
            tag the record keeps, or its recorded checkout's declarations
            (runner_roles:) — wherever status runs. In a checkout, the roles its own
            dev.yml declares are held against too, and the roles it references from
            another project (`agent: { from: d3mlabs/ai-flow }`) are read from that
            project's dev.yml at the series this checkout's lock pins it at (the
            address d3mlabs/ai-flow:agent@v1 for a lock at 1.x; the project's own
            series when the lock pins nothing from it) and held as the declaring
            project's own role: the org pool's contract is judged here as there,
            and the repo's lane beside it. Whether this repo is granted a pool is
            read from the pool at GitHub — a definite fact from any checkout, with
            `dev runner grant <repo> --role <address>` as the remedy. A slot of a
            role nothing at hand names and whose record keeps no address is known
            by its runner group alone, its reach shown but not judged. A role's
            record that names no address (`role_address`) was written before dev
            kept one: it lends no role, and the slot is drift on its line, the
            recorded register run its remedy — register rewrites the record with
            the address.

            A slot still carrying the job-started hook dev 0.9.x installed (its .env
            keys, its script) is a finding: hosts run what the checkout's lock says,
            and the next `dev runner register` removes the hook.

            A confined role's identity — the user its work step runs as — is
            `#{Dev::RunnerRole::Confinement::USER}` on every host; the declaration says only that the role is
            confined. Its facts (the user, group memberships, sudoers edge, data root,
            brew locks, engine) land in the host frame. A slot's record naming another
            user (a register that let the host name it) is drift on the slot's line;
            `dev runner register` rewrites it.

            #{CHECK_FLAG} inspects the host's posture alone — the runner user and its login,
            the toolchain, the confined identity (its user, group memberships, sudoers
            edge, data root, brew locks), the WSL runner host, host tooling — and exits 1
            when any fact is red. GitHub is not asked: the family facts need the org
            token and are the human's run, and a referenced role (read from its
            declaring repo) is left out. Which roles are enrolled is read from each
            enrollment's own records — the confined identity register recorded, and the
            recorded checkout's declarations — so it runs in every job on the job's identity;
            a host whose posture is behind the running dev's contract goes red in the
            job's log, naming `dev runner up` — the operator's converge — as the remedy:
            a job inspects posture and rewrites none of it.
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<id>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "id", optional: true,
              desc: "a family id — a frame's title, `<scope>[:<group>]:<role>[:<n>]` — or any prefix of one: only what it covers " \
                "(#{Dev::RunnerFamily::Id::EXAMPLE} the family, #{Dev::RunnerFamily::Id::EXAMPLE}:2 one slot, d3mlabs:ai-flow the group and its families, d3mlabs the org's)",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(CHECK_FLAG, desc: "the host's posture alone, GitHub not asked: the host frame and the posture line, exit 1 when any fact is red — for every job, on its own identity"),
          ]
        end

        # What the id can be, from discovery alone (offline; never gh):
        # every id and prefix this host's enrollments answer to, in
        # discovery order — so typing an org narrows to its groups, a
        # group to its roles, a role to its slots. Nothing once one is
        # named.
        sig { override.params(words: T::Array[String]).returns(T::Array[String]) }
        def completions(words)
          return [] if words.any? { |word| !word.start_with?("--") }

          # Only the runner user's home is read of it; it speaks for nothing.
          runner_user = @runner_user_factory.call(Dev::NoUi.new(out: $stderr))
          discovery = runner_user ? @discovery.also_under(runner_user.home) : @discovery
          discovery.ids.values.flat_map(&:prefixes).uniq.map(&:to_s)
        end

        # The full report, narrowed to an id when one is given, or with
        # `--check` the host's posture alone (Dev::RunnerStatus#check
        # raises on drift; the boundary exits 1). `--check` asks GitHub
        # nothing, so a referenced role — read from its declaring repo — is
        # not among the roles it holds slots against.
        #
        # @raise [CheckWithIdError] `--check` with an id
        # @raise [Dev::RunnerFamily::Id::MalformedIdError] an id that is not one
        # @raise [Dev::RunnerStatus::PostureDriftError] `--check`, with a red fact
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          project = context.project
          check = args.flag?(CHECK_FLAG)
          reference = args.positionals.first
          raise CheckWithIdError, "#{CHECK_FLAG} reads the whole host's posture — it takes no id" if check && reference

          # Parsed before the inspector is built: a malformed id is a usage
          # error, not a reason to open the sudo session.
          selector = reference && Dev::RunnerFamily::Id.parse(reference)
          entries = project&.runner_roles || {}
          entries = entries.select { |_name, entry| entry.is_a?(Dev::RunnerRole::Declaration) } if check
          status = @runner_status_factory.call(
            project&.project_images&.containerized? || false,
            project&.root,
            entries,
            context.ui,
          )
          check ? status.check : status.report(selector)
        end
      end
    end
  end
end

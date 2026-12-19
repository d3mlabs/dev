# typed: strict
# frozen_string_literal: true

require "set"
require "dev/deps/dependency"
require "dev/enrolled_runner"
require "dev/lifecycle/project_version"
require "dev/lifecycle/release_tag"
require "dev/lifecycle/series"
require "dev/reach"
require "dev/runner_group_contract"
require_relative "value_equality"

module Dev
  # What a runner is for: the one thing a registration declares. The
  # labels it advertises, the runner group its slots join, whether its
  # work step runs confined, its name and directory, and its reach
  # (Reach) all derive from the role.
  #
  # One role is builtin: `build-host` — a repo's own label or `--labels`,
  # no group, not confined. Every other role is **declared** in a
  # project's dev.yml (`runner_roles:`), which may give it a runner group
  # pinned to the project's own workflows (`group:` + `workflows:`) and
  # say its work step runs **confined** (`confined: true`, Confinement):
  # as a separate non-admin identity, one name on every host
  # (Confinement::USER; JobIdentity converges it at register). A declared
  # role's pins are at the
  # project's series — `v<major>` from its VERSION — so the declaration
  # names workflow paths and is bound to the project's repo and version
  # at register (Declaration#bind). Which project declares which roles
  # is that project's business: dev knows none by name.
  #
  # A declared role is **addressed** from any directory as
  # `owner/repo:name[@ref]` (Address::AtRepo): the declaring project's
  # dev.yml is read at its series tag — the ref the role's group pins its
  # workflows at — and the declaration bound there (AddressedDeclaration);
  # a bound declared role carries its address (#address), so a remedy
  # names the run that converges it from any directory, and the project's
  # version it was read at (#version), so a slot's record can say what it
  # was registered against and status what the series reads now. The
  # same declaration, **published** by its project as a roles archive
  # (`<project>-roles-<version>.zip`, one `<name>.yml` per role, plans#105)
  # and pinned by a consumer's lock, is addressed as
  # `<project>:<name>[@<version>]` (Address::Pinned) and read from the
  # archive's tree (Cli::RoleArchiveLoader) into the same read, bound to
  # the pin's repo and version. A role's placement — `group:` and its
  # `visibility:` — is moving out of the declaration into the fleet
  # owner's pools file; a declaration still carrying it is read for one
  # release with a notice (#placement_notice). A
  # project may instead **reference** a role another project declares
  # (`runner_roles: agent: { from: d3mlabs/ai-flow }`, Reference), an
  # alias for the address `d3mlabs/ai-flow:agent` read at the series the
  # referencing checkout's lock pins the project at (`@v1` for a lock at
  # 1.x; the project's own series when the lock pins nothing from it): a
  # lane belongs to the project whose jobs run on it, and the shape it
  # borrows — labels, confinement — is read at the address, never
  # retyped. A referenced role binds at repo scope only
  # (Declaration#as_referenced).
  #
  # A role says nothing about what its jobs run: every slot's jobs run
  # the checkout they are given, and what that checkout needs — a
  # deployed tool among it — is its lock's, installed by the job's own
  # `dev up`. The role's verbs are enrollment acts.
  #
  # A role whose group carries a workflow pin is org-scoped, since only a
  # group can carry the pin; a build host is its repo's.
  #
  # Family identity is `(scope, host, role)`: a host plays each role at
  # most once per scope. An enrollment GitHub lists is matched to a role
  # by its labels (`claims?`); one GitHub has lost, by the pool its
  # `.runner` record names. Names and dirs are never parsed for this.
  # A slot inspected away from its declaring checkout is known by its
  # pool alone (`pooled`): the record says which group, not which role.
  class RunnerRole
    extend T::Sig
    include Dev::ValueEquality::Derived

    # A dev.yml role that cannot be: the builtin's name, no labels, a group
    # without the pin that makes it dev's to converge, a pin without a
    # group to carry it, a workflow path outside `.github/workflows/`, or
    # a project version no series can be read from.
    class DeclarationError < RuntimeError; end

    BUILD_HOST_NAME = "build-host"

    # Where docs/runners.md lays out which scope a registration gets for
    # which owner and visibility, and why a public repo at repo scope is
    # refused.
    SCOPE_DOC_URL = "https://github.com/d3mlabs/dev/blob/main/docs/runners.md#scope"

    # GitHub's default runner group, where a registration naming no group
    # lands; every repo-scoped registration records it.
    DEFAULT_POOL = "Default"

    # The plan moving a role's placement (`group:`, `visibility:`) out of
    # the declaration and into the fleet owner's pools file, which the
    # one-release notice names (#placement_notice).
    FLEET_PLAN = "plans#105"

    # How a lock pins a project whose roles are read: a gh pin — the
    # project installed as a release's assets (its roles archive among
    # them) or as a source tree — whose metadata names the repo it came
    # from. A reference reads its series from such a pin
    # (Reference#address_for); a pinned address is read from the archive
    # one installed (Cli::RoleArchiveLoader).
    PIN_INTEGRATION = :gh
    PIN_REPO_KEY = "repo"

    # Where a project's reusable workflows live; a declared role pins paths
    # under it. GitHub's spelling of a pin is `<owner/repo>/<path>@<ref>`.
    WORKFLOWS_DIR = ".github/workflows/"

    # How a role came to be: the builtin build host, a dev.yml declaration,
    # a dev.yml reference to another project's declaration, or an
    # enrollment known by its pool alone.
    class Kind < T::Enum
      enums do
        BuildHost = new("build-host")
        Declared = new("declared")
        Referenced = new("referenced")
        Pooled = new("pooled")
      end
    end

    # Whether a role's work step runs **confined**: as a separate
    # non-admin identity, not as the user whose service runs the job.
    # Every job has a step that owns the host (`dev up` installs the lock
    # through the runner user's brew and docker), so a job is either one
    # unconfined step (a build host, the orchestrator) or an unconfined
    # converge step followed by a confined work step (an agent).
    # `confined: true` says the role has the second step.
    #
    # The need is the declaration's; the identity is the rule's. Nothing
    # in a dev.yml names the user, and neither does a host: the confined
    # identity is USER on every host, as the runner user is one name on
    # every Linux host (RunnerUser::DEFAULT_NAME) — one name is what makes
    # a confined role's record, its sudoers drop-in and `dev runner
    # status`'s reading of them the same thing everywhere. `dev runner
    # register` converges it, writes it into the slot's service
    # environment — what the dispatcher reads — and into the slot's
    # record (SlotRegistration#confined_as), so a record from before the
    # rule still reads; a record naming another user is drift status
    # reports. On a Linux host whose checkout pins an image the identity
    # is the project's container under the same name
    # (JobIdentity::InContainer).
    #
    # One release reads the retired spelling, `job_identity: ai-agent`, as
    # `confined: true` (LEGACY), and register prints #deprecation; the
    # parser refuses any other user named there, since honouring it would
    # let a repo pick a host's user again. Delete the legacy form with the
    # next release.
    class Confinement
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The dev.yml key, and the one it replaces.
      KEY = "confined"
      LEGACY_KEY = "job_identity"

      # The confined identity's user, on every host.
      USER = "ai-agent"

      # @param confined [Boolean]
      # @param legacy_spelling [Boolean] declared as `job_identity:`; only with `confined`
      sig { params(confined: T::Boolean, legacy_spelling: T::Boolean).void }
      def initialize(confined:, legacy_spelling: false)
        @confined = confined
        @legacy_spelling = legacy_spelling
      end

      # The role's work step runs as the service's user.
      NONE = T.let(new(confined: false).freeze, Confinement)

      # `confined: true`: the work step runs as USER.
      CONFINED = T.let(new(confined: true).freeze, Confinement)

      # `job_identity: ai-agent`, the retired spelling of CONFINED: the
      # same role, with #deprecation to print.
      LEGACY = T.let(new(confined: true, legacy_spelling: true).freeze, Confinement)

      sig { returns(T::Boolean) }
      def confined?
        @confined
      end

      # The identity's user: USER for a confined role; nil for an
      # unconfined one, whose jobs run as the service's user.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def user
        USER if @confined
      end

      # The one-release warning for a declaration still spelling
      # `job_identity:`; nil for the current spelling.
      #
      # @param role_name [String] the role declaring it
      # @return [String, nil]
      sig { params(role_name: String).returns(T.nilable(String)) }
      def deprecation(role_name)
        return nil unless @legacy_spelling

        "runner role '#{role_name}' declares `#{LEGACY_KEY}: #{USER}`, read as `#{KEY}: true` for one release — " \
          "the confined identity is #{USER} on every host; declare `#{KEY}: true` in its dev.yml"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@confined, @legacy_spelling]
      end
    end

    # Where a role's declaration is read from, from any directory, in one
    # of two forms the one grammar spells (`<source>:<name>[@<ref>]`):
    #
    # - **at a repo** (AtRepo): `owner/repo:name[@ref]` — the declaring
    #   project's repo, the role's name under its `runner_roles:`, and
    #   optionally the ref its dev.yml is read at. With no ref the
    #   declaration is read at the project's series tag (`v<major>` of its
    #   VERSION), the ref the role's group pins its workflows at, so a host
    #   is held against the released contract; `@ref` reads an unreleased
    #   one (`@main`).
    # - **pinned** (Pinned): `<project>:<name>[@<version>]` — a role inside
    #   the roles archive a project publishes (`<project>-roles-<version>.zip`,
    #   plans#105) and a consumer's lock pins: the pin's name, the role's
    #   file in the archive, and the version pinned. Read from the
    #   archive's tree (Cli::RoleArchiveLoader), never from GitHub.
    #
    # The first segment tells the forms apart: a repo has one `/`, a pin's
    # name none. The grammar lives here alone: `--role` parses it, a
    # `from:` reference spells one (Reference#address), the registration
    # record keeps one (SlotRegistration#role_address) and a fleet's plan
    # writes the pinned form.
    class Address
      extend T::Sig
      extend T::Helpers
      include Dev::ValueEquality::Derived
      abstract!
      sealed!

      # Not `owner/repo:name[@ref]` nor `<project>:<name>[@<version>]`.
      class MalformedAddressError < ArgumentError; end

      EXAMPLE = "d3mlabs/ai-flow:agent"
      PINNED_EXAMPLE = "ai-flow:agent@1.3.0"

      # The source — a repo or a pin's name, free of `:`, `@` and blanks;
      # how many `/` it carries decides the form — the role's name, and
      # whatever follows the `@`.
      PATTERN = /\A(?<source>[^:@\s]+):(?<name>[^\/:@\s]+)(?:@(?<ref>\S+))?\z/

      # The role's name: the key under the declaring project's
      # `runner_roles:`, the file's stem in a roles archive.
      sig { returns(String) }
      attr_reader :name

      # Where the declaration is read: a git ref for the repo form (nil
      # for the project's series tag), the pinned version for the pinned
      # form (nil for whatever the lock pins).
      sig { returns(T.nilable(String)) }
      attr_reader :ref

      # @param name [String] the role's name
      # @param ref [String, nil] the ref, or the version
      sig { params(name: String, ref: T.nilable(String)).void }
      def initialize(name:, ref: nil)
        @name = name
        @ref = ref
      end

      class << self
        extend T::Sig

        # Whether a `--role` value spells an address rather than a bare
        # name: it names a repo (`/`) or a role in one (`:`). A spelling
        # that then fails to parse is a malformed address, not a name.
        #
        # @param text [String]
        # @return [Boolean]
        sig { params(text: String).returns(T::Boolean) }
        def spelled?(text)
          text.include?(":") || text.include?("/")
        end

        # @param text [String] `owner/repo:name[@ref]` or `<project>:<name>[@<version>]`
        # @return [Address] AtRepo when the source names a repo, Pinned when it names a pin
        # @raise [MalformedAddressError]
        sig { params(text: String).returns(Address) }
        def parse(text)
          match = PATTERN.match(text)
          source = match && T.must(match[:source])
          raise MalformedAddressError, malformed(text) unless match && source && source.count("/") <= 1

          name = T.must(match[:name])
          return Pinned.new(project: source, name: name, ref: match[:ref]) unless source.include?("/")

          AtRepo.new(repo: source, name: name, ref: match[:ref])
        rescue EnrolledRunner::MalformedRepoError
          raise MalformedAddressError, malformed(text)
        end

        private

        # @param text [String] what was typed
        # @return [String] the refusal, naming both forms
        sig { params(text: String).returns(String) }
        def malformed(text)
          "#{text.inspect} is not a role address — owner/repo:name, optionally @ref (#{EXAMPLE}, #{EXAMPLE}@main), " \
            "or a role in a pinned roles archive, <project>:<name>, optionally @<version> (#{PINNED_EXAMPLE})"
        end
      end

      # The first segment as spelled: the repo, or the pin's name.
      sig { abstract.returns(String) }
      def source; end

      # The same role, read at `ref`.
      #
      # @param ref [String] the ref, or the version
      # @return [Address] the same form
      sig { abstract.params(ref: String).returns(Address) }
      def at(ref); end

      # The role alone, at no ref: what identifies it wherever it is read.
      #
      # @return [Address] self when it names no ref
      sig { abstract.returns(Address) }
      def without_ref; end

      # @return [String] `<source>:<name>`, `@<ref>` appended when one is named
      sig { returns(String) }
      def to_s
        ref = @ref
        ref ? "#{source}:#{@name}@#{ref}" : "#{source}:#{@name}"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [source, @name, @ref]
      end

      # `owner/repo:name[@ref]`: the declaring project's dev.yml, read at a
      # ref — the form every runner verb takes and a bound role carries.
      class AtRepo < Address
        extend T::Sig
        extend T::Helpers
        final!

        # The declaring project's repo, "owner/repo".
        sig(:final) { returns(String) }
        attr_reader :repo

        # @param repo [String] the declaring project's "owner/repo"
        # @param name [String] the role's name
        # @param ref [String, nil] the ref to read at; nil for the series tag
        # @raise [Dev::EnrolledRunner::MalformedRepoError] when the repo is not an owner and a name
        sig(:final) { params(repo: String, name: String, ref: T.nilable(String)).void }
        def initialize(repo:, name:, ref: nil)
          # The one owner/repo check dev has; the enrolled runner it derives
          # is not wanted, the refusal is.
          EnrolledRunner.for(repo)
          @repo = repo
          super(name: name, ref: ref)
        end

        # The declaring project's owner: the org a grouped role's pool is at.
        sig(:final) { returns(String) }
        def org
          T.must(@repo.split("/").first)
        end

        sig(:final) { override.returns(String) }
        def source
          @repo
        end

        sig(:final) { override.params(ref: String).returns(AtRepo) }
        def at(ref)
          AtRepo.new(repo: @repo, name: @name, ref: ref)
        end

        sig(:final) { override.returns(AtRepo) }
        def without_ref
          @ref.nil? ? self : AtRepo.new(repo: @repo, name: @name)
        end
      end

      # `<project>:<name>[@<version>]`: a role in the roles archive a
      # consumer's lock pins from the project — the form a fleet's pools
      # file names a role by and its plan writes with the version pinned.
      class Pinned < Address
        extend T::Sig
        extend T::Helpers
        final!

        # The pin's name: the publishing project's, as the lock spells it.
        sig(:final) { returns(String) }
        attr_reader :project

        # @param project [String] the pin's name
        # @param name [String] the role's name
        # @param ref [String, nil] the version pinned; nil for whatever the lock pins
        sig(:final) { params(project: String, name: String, ref: T.nilable(String)).void }
        def initialize(project:, name:, ref: nil)
          @project = project
          super(name: name, ref: ref)
        end

        sig(:final) { override.returns(String) }
        def source
          @project
        end

        sig(:final) { override.params(ref: String).returns(Pinned) }
        def at(ref)
          Pinned.new(project: @project, name: @name, ref: ref)
        end

        sig(:final) { override.returns(Pinned) }
        def without_ref
          @ref.nil? ? self : Pinned.new(project: @project, name: @name)
        end
      end
    end

    # A declaration read at an address (Cli::RoleAddressLoader from a
    # dev.yml at a ref, Cli::RoleArchiveLoader from a pinned roles
    # archive): what the source states for the role at the ref it was
    # read at, with the declaring project's repo and version there —
    # bound on demand as the project's own role (#bind, its pins at the
    # project's repo and series) or as the shape a lane borrows
    # (#as_referenced). One read type for both sources: what differs is
    # where the repo comes from — the address's for a dev.yml read, the
    # pin's for an archive read — and the role bound is the same.
    class AddressedDeclaration
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The address as asked: where the declaration came from.
      sig { returns(Address) }
      attr_reader :address

      # The declaring project's repo, "owner/repo": what the role binds to.
      sig { returns(String) }
      attr_reader :repo

      # The ref the declaration was read at: the address's, else the
      # series tag; the version pinned for an archive read.
      sig { returns(String) }
      attr_reader :ref

      # The project's VERSION, whose series the pins name; nil when it keeps none.
      sig { returns(T.nilable(String)) }
      attr_reader :version

      sig { returns(Declaration) }
      attr_reader :declaration

      # @param address [Address]
      # @param repo [String] the declaring project's "owner/repo"
      # @param ref [String]
      # @param version [String, nil]
      # @param declaration [Declaration]
      sig { params(address: Address, repo: String, ref: String, version: T.nilable(String), declaration: Declaration).void }
      def initialize(address:, repo:, ref:, version:, declaration:)
        @address = address
        @repo = repo
        @ref = ref
        @version = version
        @declaration = declaration
      end

      # The project's own role: bound to the declaring project's repo at
      # its series (Declaration#bind).
      #
      # @return [Dev::RunnerRole]
      # @raise [DeclarationError] when the role pins workflows and the project keeps no semver VERSION
      sig { returns(RunnerRole) }
      def bind
        @declaration.bind(repo: @repo, version: @version)
      end

      # The shape a lane borrows (Declaration#as_referenced).
      #
      # @return [Dev::RunnerRole]
      sig { returns(RunnerRole) }
      def as_referenced
        @declaration.as_referenced
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@address, @repo, @ref, @version, @declaration]
      end
    end

    # A role as dev.yml states it, before the project it belongs to is
    # known: the workflow pins name paths in the project and are bound to
    # the project's repo and series at register (#bind). Everything else
    # is the role's as declared.
    class Declaration
      extend T::Sig
      include Dev::ValueEquality::Derived

      sig { returns(String) }
      attr_reader :name

      sig { returns(T::Array[String]) }
      attr_reader :labels

      # The org runner group the role's slots join; nil for a role in no group.
      sig { returns(T.nilable(String)) }
      attr_reader :group

      # The group's visibility, GitHub's spelling (RunnerGroupContract).
      sig { returns(String) }
      attr_reader :visibility

      # The project's own workflow paths the group is pinned to.
      sig { returns(T::Array[String]) }
      attr_reader :workflows

      # Whether the role's work step runs confined (`confined: true`).
      sig { returns(Confinement) }
      attr_reader :confinement

      # @param name [String]
      # @param labels [Array<String>]
      # @param group [String, nil]
      # @param visibility [String]
      # @param workflows [Array<String>]
      # @param confinement [Confinement]
      sig do
        params(
          name: String,
          labels: T::Array[String],
          group: T.nilable(String),
          visibility: String,
          workflows: T::Array[String],
          confinement: Confinement,
        ).void
      end
      def initialize(name:, labels:, group: nil, visibility: RunnerGroupContract::SELECTED, workflows: [], confinement: Confinement::NONE)
        @name = name
        @labels = labels
        @group = group
        @visibility = visibility
        @workflows = workflows
        @confinement = confinement
      end

      # The role bound to its project: each workflow path pinned at the
      # project's repo and series tag (`<repo>/<path>@refs/tags/v<major>`),
      # the version carried on the role (RunnerRole#version) as the one
      # the declaration was read at.
      #
      # @param repo [String] the project's "owner/repo"
      # @param version [String, nil] the project's VERSION; needed only
      #   when the role pins workflows
      # @return [Dev::RunnerRole]
      # @raise [DeclarationError] when the role pins workflows and the
      #   project declares no semver version to take the series from
      sig { params(repo: String, version: T.nilable(String)).returns(RunnerRole) }
      def bind(repo:, version:)
        place(group: group, visibility: visibility, repo: repo, version: version)
      end

      # The role bound to its project and placed where a pool puts it
      # (plans#105): the pool's group and visibility stand in for the
      # declaration's own, which is leaving the role; no group places it
      # at repo scope. The pins are the role's, at the project's repo and
      # series, whichever group carries them.
      #
      # @param group [String, nil] the pool's runner group; nil for a repo-scoped pool
      # @param visibility [String] the group's visibility (RunnerGroupContract)
      # @param repo [String] the project's "owner/repo"
      # @param version [String, nil] the project's VERSION; needed only
      #   when the role pins workflows
      # @return [Dev::RunnerRole]
      # @raise [DeclarationError] when the role pins workflows and the
      #   project declares no semver version, or is placed in a group
      #   while pinning no workflows — a declared role's group is pinned
      sig { params(group: T.nilable(String), visibility: String, repo: String, version: T.nilable(String)).returns(RunnerRole) }
      def place(group:, visibility:, repo:, version:)
        contract = group && RunnerGroupContract.new(name: group, workflows: pins(repo, version), visibility: visibility)
        RunnerRole.declared(
          name: name, labels: labels, group: contract, confinement: confinement, address: Address::AtRepo.new(repo: repo, name: name), version: version,
        )
      end

      # The role as another project's reference binds it (Reference): the
      # shape a lane borrows — this role's labels and confinement — at
      # repo scope. No runner group, since a repo has none and the group is
      # the declaring project's org pool, registered by its owner. Nothing
      # of the declaring project's repo or version enters the role: the
      # version only chose which declaration was read; the lane's jobs run
      # the referencing checkout, whose lock installs the tool.
      #
      # @return [Dev::RunnerRole]
      sig { returns(RunnerRole) }
      def as_referenced
        RunnerRole.new(name: name, labels: labels, group: nil, confinement: confinement, kind: Kind::Referenced)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@name, @labels, @group, @visibility, @workflows, @confinement]
      end

      private

      # @param repo [String]
      # @param version [String, nil]
      # @return [Array<String>] GitHub's spelling of each pin
      # @raise [DeclarationError]
      sig { params(repo: String, version: T.nilable(String)).returns(T::Array[String]) }
      def pins(repo, version)
        return [] if workflows.empty?

        series = series(version)
        workflows.map { |path| "#{repo}/#{path}@refs/tags/#{series}" }
      end

      # The project's series, from its VERSION — a release's
      # `major.minor.patch`, as every pin and deploy of the project reads it.
      #
      # @param version [String, nil] the project's VERSION
      # @return [Lifecycle::Series]
      # @raise [DeclarationError] when there is no semver version to take it from
      sig { params(version: T.nilable(String)).returns(Lifecycle::Series) }
      def series(version)
        if version.nil?
          raise DeclarationError,
            "runner role '#{name}' pins its workflows at the project's series (v<major>), but the project keeps no " \
              "#{Lifecycle::ProjectVersion::FILE_NAME} — declare one"
        end

        Lifecycle::ProjectVersion.series_tag(version)
        Lifecycle::Series.of(version)
      rescue Lifecycle::ProjectVersion::NotSemverError => e
        raise DeclarationError, "runner role '#{name}' pins its workflows at the project's series, but #{e.message}"
      end
    end

    # A role as dev.yml references it: another project's declaration of
    # the same name, named by that project's repo —
    #
    #   runner_roles:
    #     agent:
    #       from: d3mlabs/ai-flow
    #
    # An alias for the role's address (`d3mlabs/ai-flow:agent`, #address),
    # read at the **series the referencing checkout is on**: when its lock
    # pins the declaring project (a `gh` pin from that repo), the pin's
    # major names the series tag the declaration is read at
    # (`d3mlabs/ai-flow:agent@v1` for a lock at 1.x, #address_for) — the
    # tag the checkout's workflows call — so the lane's labels, group and
    # identity are the contract its jobs actually run on, however far the
    # declaring project's `main` has moved. The pin's minor is drift
    # within the series, not a different contract, and does not enter the
    # address. A checkout pinning nothing from the project reads at the
    # project's own series tag, as a typed address does. What is borrowed
    # is the declaration's shape at repo scope (Declaration#as_referenced);
    # an org pool is declared and registered by its owner, never through a
    # reference.
    class Reference
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The referencing checkout's lock pins the declaring project at a
      # version that belongs to no series — a tag or commit that is not a
      # release — so there is no series tag to read the role at.
      class PinNamesNoSeriesError < RuntimeError; end

      # The address the reference is an alias for: the declaring repo's
      # role of this name, at no ref — the role's identity, and the
      # spelling its owner registers the pool by.
      sig { returns(Address::AtRepo) }
      attr_reader :address

      # @param name [String] the role's name, in both projects' dev.yml
      # @param declaring_repo [String] the declaring project's "owner/repo"
      # @raise [Dev::EnrolledRunner::MalformedRepoError] when the repo is not an owner and a name
      sig { params(name: String, declaring_repo: String).void }
      def initialize(name:, declaring_repo:)
        @address = T.let(Address::AtRepo.new(repo: declaring_repo, name: name), Address::AtRepo)
      end

      sig { returns(String) }
      def name
        @address.name
      end

      # The declaring project's repo, "owner/repo".
      sig { returns(String) }
      def declaring_repo
        @address.repo
      end

      # The address the reference reads at from a checkout whose lock is
      # +pins+: the role at the series tag of the version the lock pins
      # from the declaring project (`@v1` for a pin at `v1.4.2` or
      # `1.4.2`), or the bare address — the project's own series — when the
      # lock pins nothing from it.
      #
      # @param pins [Array<Dev::Deps::Dependency>] the referencing checkout's lock
      # @return [Address::AtRepo]
      # @raise [PinNamesNoSeriesError] when the lock pins the project at a version of no series
      sig { params(pins: T::Array[Deps::Dependency]).returns(Address::AtRepo) }
      def address_for(pins)
        pin = pins.find do |candidate|
          candidate.integration == PIN_INTEGRATION && candidate.metadata[PIN_REPO_KEY].to_s.casecmp?(declaring_repo)
        end
        return @address if pin.nil?

        # A gh pin's version is the release's tag, `v1.4.2` or `1.4.2`.
        word = pin.version.to_s.delete_prefix(Lifecycle::ReleaseTag::PREFIX)
        @address.at(Lifecycle::Series.of(word).to_s)
      rescue Lifecycle::Series::NotAVersionError
        raise PinNamesNoSeriesError,
          "runner role '#{name}' is referenced from #{declaring_repo}, which this checkout's lock pins at " \
            "#{T.must(pin).version.to_s.inspect} — a version of no series (v<major>), so there is no series tag to read the " \
            "role at: pin a release of the project (`gh \"#{declaring_repo}\", \"^1\"` in dependencies.rb), or address the " \
            "role at a ref (--role #{@address}@<ref>)"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@address]
      end
    end

    # What a `runner_roles:` entry is: a role declared here, or a reference
    # to one declared by another project.
    Entry = T.type_alias { T.any(Declaration, Reference) }

    sig { returns(String) }
    attr_reader :name

    sig { returns(T::Array[String]) }
    attr_reader :labels

    # The org-side contract the role's slots join; nil for a role whose
    # runners sit in Default.
    sig { returns(T.nilable(RunnerGroupContract)) }
    attr_reader :group

    # Whether the role's work step runs confined — as Confinement::USER
    # (JobIdentity converges it) — or as the runner user.
    sig { returns(Confinement) }
    attr_reader :confinement

    # Where the role is declared, for a declared role bound to its
    # project (Declaration#bind): the spelling every verb takes from any
    # directory, so a remedy can name the run that converges the role
    # without naming a checkout. Always the repo form — a role read from a
    # pinned archive binds to the pin's repo, and its identity is that
    # repo's role; where it was read is the read's (AddressedDeclaration).
    # nil for the build host, a role known by its pool alone, and a lane's
    # borrowed shape (as_referenced).
    sig { returns(T.nilable(Address::AtRepo)) }
    attr_reader :address

    # The declaring project's VERSION the role was bound at
    # (Declaration#bind): the version whose series the pins name, and the
    # side `dev runner status` holds a slot's recorded version against
    # (SlotRegistration#role_version). nil for the build host, a role
    # known by its pool alone, a lane's borrowed shape, and a declaration
    # bound to a project that keeps no VERSION.
    sig { returns(T.nilable(String)) }
    attr_reader :version

    # @param name [String]
    # @param labels [Array<String>]
    # @param group [Dev::RunnerGroupContract, nil]
    # @param confinement [Confinement]
    # @param kind [Kind]
    # @param address [Address::AtRepo, nil]
    # @param version [String, nil]
    sig do
      params(
        name: String, labels: T::Array[String], group: T.nilable(RunnerGroupContract), confinement: Confinement, kind: Kind,
        address: T.nilable(Address::AtRepo), version: T.nilable(String),
      ).void
    end
    def initialize(name:, labels:, group:, confinement:, kind:, address: nil, version: nil)
      @name = name
      @labels = labels
      @group = group
      @confinement = confinement
      @kind = kind
      @address = address
      @version = version
    end

    class << self
      extend T::Sig

      # A build host: the repo's own runner (its label), or a custom
      # capability set, optionally in a human's group (`--group`).
      # Confined only where a slot's registration record says so: a
      # declared role at its repo, read where its declaration is not at
      # hand, is a build host whose identity still has facts to inspect.
      #
      # @param labels [Array<String>]
      # @param group [Dev::RunnerGroupContract, nil] a human's group; never a pinned one
      # @param confined [Boolean] whether a record names a confined identity for the slot
      # @return [Dev::RunnerRole]
      sig { params(labels: T::Array[String], group: T.nilable(RunnerGroupContract), confined: T::Boolean).returns(RunnerRole) }
      def build_host(labels:, group: nil, confined: false)
        new(name: BUILD_HOST_NAME, labels: labels, group: group, confinement: confined ? Confinement::CONFINED : Confinement::NONE, kind: Kind::BuildHost)
      end

      # A role a project declares (Declaration#bind, or a shipped alias).
      # Its group, when it has one, is dev's to converge, so it carries a
      # pin: an unpinned group is a human's, and a role in one is a build
      # host with `--group`.
      #
      # @param name [String]
      # @param labels [Array<String>]
      # @param group [Dev::RunnerGroupContract, nil]
      # @param confinement [Confinement]
      # @param address [Address::AtRepo, nil] where the role is declared, when bound to its project
      # @param version [String, nil] the declaring project's VERSION the role was bound at
      # @return [Dev::RunnerRole]
      # @raise [DeclarationError]
      sig do
        params(
          name: String, labels: T::Array[String], group: T.nilable(RunnerGroupContract), confinement: Confinement,
          address: T.nilable(Address::AtRepo), version: T.nilable(String),
        ).returns(RunnerRole)
      end
      def declared(name:, labels:, group: nil, confinement: Confinement::NONE, address: nil, version: nil)
        raise DeclarationError, "runner role '#{name}' is builtin — a dev.yml role needs another name" if name == BUILD_HOST_NAME
        raise DeclarationError, "runner role '#{name}' declares no labels" if labels.empty?
        if group && !group.owned?
          raise DeclarationError,
            "runner role '#{name}' names group '#{group.name}' but pins no workflows — a declared role's group is pinned to the " \
              "project's own workflows (workflows: [.github/workflows/<file>.yml]); a human's group is a build host's (--group)"
        end

        new(name: name, labels: labels, group: group, confinement: confinement, kind: Kind::Declared, address: address, version: version)
      end

      # A role known by its pool alone: slots in a runner group whose
      # declaration is not at hand (`dev runner status` away from the
      # declaring checkout). Named for the group; whether the group is
      # pinned — a declared role's — or a human's is GitHub's to say.
      #
      # @param pool [String] the group the slots' `.runner` records name
      # @param labels [Array<String>] GitHub's labels for the slot; empty when lost
      # @param confined [Boolean] whether a record names a confined identity for the slot
      # @return [Dev::RunnerRole]
      sig { params(pool: String, labels: T::Array[String], confined: T::Boolean).returns(RunnerRole) }
      def pooled(pool:, labels:, confined: false)
        new(name: pool, labels: labels, group: RunnerGroupContract.new(name: pool), confinement: confined ? Confinement::CONFINED : Confinement::NONE, kind: Kind::Pooled)
      end

      # The role a slot plays, from its pool and GitHub's labels, among
      # the roles declared at hand: a declared role whose group is the
      # pool (an org slot), else one that claims the labels (a declared
      # role registered at its repo joins no group; a shared label keeps a
      # slot whose labels drifted in its family, where the drift is a
      # finding rather than a family that vanished); with no declaration
      # matching, a build host for a slot registered into no group, else a
      # pooled role. A lost slot has no labels left to read — GitHub was
      # their home.
      #
      # Two pools, because they answer different questions. `pool` is the
      # group GitHub has the slot in (falling back to the record's when
      # GitHub was not read): the group a declared role is matched by,
      # since `dev runner register` moves a slot between groups after
      # config.sh (RunnerGroups#place!) and the `.runner` record keeps the
      # name it was registered into. `registered` is that record's pool:
      # what dev registered the slot as — a build host names no group, so
      # one a human moved into a group of their own is a build host still,
      # not a role known by its pool alone.
      #
      # @param pool [String] the group GitHub has the slot in, else the record's `poolName`
      # @param labels [Array<String>, nil] GitHub's labels; nil when GitHub has lost the slot
      # @param declared [Hash{String => Dev::RunnerRole}] the roles declared at hand, by name
      # @param registered [String] the record's `poolName` (defaults to `pool`)
      # @param confined [Boolean] whether the slot's registration record names a
      #   confined identity (SlotRegistration#confined_as); carried by a role no
      #   declaration names, so its facts are inspected anyway
      # @return [Dev::RunnerRole]
      sig do
        params(
          pool: String, labels: T.nilable(T::Array[String]), declared: T::Hash[String, RunnerRole], registered: String,
          confined: T::Boolean,
        ).returns(RunnerRole)
      end
      def for_slot(pool:, labels:, declared: {}, registered: pool, confined: false)
        by_pool = pool == DEFAULT_POOL ? nil : declared.values.find { |role| role.pool_name == pool }
        return by_pool if by_pool

        by_labels = labels && declared.values.find { |role| role.claims?(labels) }
        return by_labels if by_labels
        return build_host(labels: labels || [], confined: confined) if registered == DEFAULT_POOL

        pooled(pool: pool, labels: labels || [], confined: confined)
      end
    end

    sig { returns(T::Boolean) }
    def build_host?
      @kind == Kind::BuildHost
    end

    sig { returns(T::Boolean) }
    def declared?
      @kind == Kind::Declared
    end

    # Whether the role was bound through a reference to another project's
    # declaration (Declaration#as_referenced): the checkout to re-register
    # it from is the one that references it.
    sig { returns(T::Boolean) }
    def referenced?
      @kind == Kind::Referenced
    end

    sig { returns(T::Boolean) }
    def pooled?
      @kind == Kind::Pooled
    end

    # Whether the role's work step runs as a confined identity
    # (Confinement#confined?).
    sig { returns(T::Boolean) }
    def confined?
      @confinement.confined?
    end

    # The one-release notice for a declared role still carrying its
    # placement — `group:` and its `visibility:` — which plans#105 moves
    # to the fleet owner's pools file: a role says what its jobs need
    # (labels, workflows, confinement); where its slots go is the owner
    # of the machines' to say. Read and honoured this release, as
    # Confinement#deprecation is; nil for a role declaring no group, and
    # for a build host's `--group`, a human's placement typed on the host
    # rather than declared. `register` prints it.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def placement_notice
      group = @group
      return nil unless declared? && group

      spelled = group.open? ? "group: { name: #{group.name}, visibility: #{group.visibility} }" : "group: #{group.name}"
      "runner role '#{@name}' declares `#{spelled}` — a role says what its jobs need (labels, workflows, confined); where " \
        "its slots go, the group and its visibility, is the fleet owner's, declared in the fleet repo's pools file " \
        "(#{FLEET_PLAN}); read from the role for one release"
    end

    # The role as it enrolls at a repo (a lane, `--repo`): the same labels
    # and confinement, no runner group. Runner groups partition an org's
    # runners and a repo has none — config.sh refuses a group name there —
    # so a declared role's group is its org-scope reach and nothing else; a
    # repo-scoped slot's reach is the repo's workflows.
    #
    # @return [Dev::RunnerRole] self when the role already has no group
    sig { returns(RunnerRole) }
    def at_repo_scope
      return self if @group.nil?

      self.class.new(name: @name, labels: @labels, group: nil, confinement: @confinement, kind: @kind, address: @address, version: @version)
    end

    # Whether the role has a pinned runner group of its own — the scope a
    # declaration fixes: such a role registers at its project's org, its
    # runners join that group and the group's pin fixes which workflows
    # reach them. Registered at a repo (a lane), the role is that repo's
    # like any other.
    sig { returns(T::Boolean) }
    def org_scoped?
      group = @group
      !group.nil? && group.owned?
    end

    # The runner group the role's slots record in `.runner` (`poolName`):
    # the contract's, else GitHub's Default — what tells a lost
    # enrollment's family.
    sig { returns(String) }
    def pool_name
      @group&.name || DEFAULT_POOL
    end

    # Slot 1's runner name on a host: `<host>-<role>` for a declared role,
    # the bare host for a build host. Several roles may share a host at
    # one org scope and runner names are unique per scope, so the role is
    # part of the name.
    #
    # @param host [String] the hostname
    # @return [String]
    sig { params(host: String).returns(String) }
    def slot_base(host)
      build_host? ? host : "#{host}-#{@name}"
    end

    # What the default install dir is named after (`~/actions-runner-<suffix>`):
    # the role; for a build host, its first label sanitized. A path, never
    # identity — the `.runner` record inside is what binds a dir to anything.
    sig { returns(String) }
    def dir_suffix
      return @name unless build_host?

      sanitized = @labels.first.to_s.gsub(/[^A-Za-z0-9_.-]/, "-")
      sanitized.empty? ? "default" : sanitized
    end

    # Whether a runner advertising these labels is one of this role's: it
    # shares a label with the role — an amend moves a family's labels
    # without losing the family; a set with nothing in common is another
    # family's at the same scope (the orchestrator pool beside the agent
    # slots).
    #
    # @param labels [Array<String>] GitHub's labels for the runner
    # @return [Boolean]
    sig { params(labels: T::Array[String]).returns(T::Boolean) }
    def claims?(labels)
      @labels.intersect?(labels)
    end

    # Who may land a job on a slot of this role, for a registration made
    # for `target`. Scope fixes the first clause: a pinned role registered
    # at its org reaches through its group's workflows — from the group's
    # selected repos, or from every repo when the group is open. Any role
    # registered at a repo — a build host always, a pinned role when the
    # repo keeps slots of its own — reaches that repo through any of its
    # workflows, and is refused for a public repo: an approved fork PR's
    # workflow could then run on the host.
    #
    # @param target [Dev::Reach::Target]
    # @return [Dev::Reach]
    # @raise [Dev::Reach::ExposedError]
    sig { params(target: Reach::Target).returns(Reach) }
    def expected_reach(target)
      labels = Set.new(@labels)
      if target.org_scoped && org_scoped?
        group = T.must(@group)
        repos = group.open? ? Reach::ALL : Set[target.repo]
        return Reach.new(repos: repos, workflows: Set.new(group.workflows), labels: labels)
      end

      if target.public
        raise Reach::ExposedError,
          "#{target.repo} is public and its #{@name} runners would take jobs from any of its workflows — an approved fork PR's " \
            "YAML could land on this host. Enroll for a private repo, or put the runners in a group " \
            "pinned to the workflows that may use them (#{SCOPE_DOC_URL})."
      end

      Reach.new(repos: Set[target.repo], workflows: Reach::ANY, labels: labels)
    end

    # @return [Array] the members that constitute identity
    sig { override.returns(T::Array[T.anything]) }
    def equality_members
      [@name, @labels, @group, @confinement, @kind, @address, @version]
    end
  end
end

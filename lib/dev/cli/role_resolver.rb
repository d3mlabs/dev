# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/lifecycle/project_version"
require "dev/runner_role"
require "dev/value_equality"
require_relative "execution_context"
require_relative "role_address_loader"

module Dev
  module Cli
    # Resolves what `--role` names to a role and where it was read. Two
    # spellings:
    #
    #   --role d3mlabs/ai-flow:agent[@ref]   # an address (RunnerRole::Address)
    #   --role agent                         # a name in the enclosing checkout's runner_roles:
    #
    # An address is read from the declaring project's dev.yml at its series
    # tag (RoleAddressLoader) and bound as that project's own role — its
    # pins at the project's repo and series — from any directory. A bare
    # name is looked up in the checkout's `runner_roles:`: a declaration
    # there is bound to the checkout's repo at its series, read from the
    # tree; a `from:` reference is an alias for the address `<from>:<name>`
    # at the series the checkout's lock pins the project at
    # (RunnerRole::Reference#address_for — the project's own series when
    # the lock pins nothing from it), read like an address and bound as
    # the shape a lane borrows (RunnerRole::Declaration#as_referenced). A
    # name the checkout does not state, or a bare name outside a checkout,
    # is refused naming the three ways to state it — a builtin's name
    # (RunnerRole::BUILTIN_NAMES) that the checkout does not state naming
    # the `--labels` that enrolls it instead (`register` builds a builtin
    # before asking here; a checkout declaring or referencing the name
    # still resolves to its own).
    #
    # The answer carries the address, the ref read and the declaring
    # project's version there (Resolution), which the registration record
    # keeps (SlotRegistration#role_address, #role_ref, #role_version) so a
    # slot is held against the same declaration wherever status runs, and
    # status can say what it was registered against.
    #
    # A reference reads two ways. `#resolve` answers the lane's shape (what
    # `register` enrolls at the referencing repo); `#declaring` answers the
    # declaring project's own role at the address — the pool its group
    # names, which `grant` writes access to.
    class RoleResolver
      extend T::Sig

      # `--role` names a role the enclosing checkout's dev.yml does not
      # state, or a bare name outside a checkout. An ArgumentError: a
      # usage refusal at the CLI boundary.
      class UndeclaredRoleError < ArgumentError; end

      # `--role` names one of dev's builtins bare, which no checkout
      # states: a builtin's labels come with `--labels`. An ArgumentError:
      # a usage refusal at the CLI boundary.
      class BuiltinRoleError < ArgumentError; end

      # `--role` spells the pinned form (`<project>:<name>[@<version>]`):
      # a role in a roles archive some lock pins, which the runner verbs
      # do not read — they read a project's dev.yml at its address. The
      # fleet's plan reads pinned roles (plans#105).
      class PinnedRoleError < ArgumentError; end

      # What `--role` resolved to: the role as declared (bound to its
      # project, or as a lane's shape), the address it is declared at —
      # the repo form here; the pinned form when a fleet's plan is the
      # reader (PlanRoleResolver) — the
      # ref it was read at — nil for a declaration read from the
      # checkout's tree — and the declaring project's version there
      # (RunnerRole::AddressedDeclaration#version; the tree's VERSION for
      # a declaration of the checkout's own; nil when the project keeps
      # none). The version is the resolution's and not only the role's:
      # a lane's borrowed shape carries none (Declaration#as_referenced),
      # yet the record says what the lane was registered against. A build
      # host, declared nowhere, has no address and no version
      # (RunnerRegisterCommand builds that case).
      class Resolution < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :role, RunnerRole
        const :address, T.nilable(RunnerRole::Address)
        const :ref, T.nilable(String)
        const :version, T.nilable(String)

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [role, address, ref, version]
        end
      end

      # The checkout's "owner/repo", asked only when a declaration of its
      # own is bound (a gh read the caller owns).
      CheckoutRepo = T.type_alias { T.proc.returns(String) }

      # The checkout's lock, read only when a reference is resolved: the
      # series it pins the declaring project at is where the reference
      # reads.
      LockReader = T.type_alias { T.proc.params(root: Pathname).returns(T::Array[Deps::Dependency]) }

      # @param loader [RoleAddressLoader] reads a declaration at its address
      # @param lock_reader [Proc] the checkout's pins, by root (injectable for tests)
      sig { params(loader: RoleAddressLoader, lock_reader: LockReader).void }
      def initialize(loader: RoleAddressLoader.new, lock_reader: ->(root) { Deps::LockfileStore.new(dir: root).read.pins })
        @loader = loader
        @lock_reader = lock_reader
      end

      # @param text [String] the `--role` value: an address, or a name
      # @param project [ProjectContext, nil] the enclosing checkout; nil outside one
      # @param checkout_repo [Proc] the checkout's "owner/repo"
      # @return [Resolution]
      # @raise [Dev::RunnerRole::Address::MalformedAddressError] a spelling that names a repo but is not an address
      # @raise [PinnedRoleError] an address in the pinned form, which the runner verbs do not read
      # @raise [UndeclaredRoleError] a name the checkout does not state, or a name outside a checkout
      # @raise [Dev::RunnerRole::DeclarationError] a declaration pins workflows and its project keeps no semver VERSION
      # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError] a reference whose project the lock pins at a version of no series
      # @raise [RoleAddressLoader::NoSeriesError] an address of a project with no series tag to read at
      # @raise [RoleAddressLoader::QueryError] an address whose dev.yml cannot be read
      # @raise [RoleAddressLoader::NotDeclaredError] an address the project does not declare
      # @raise [RunnerRoleParser::RunnerRoleError] a declaring project's `runner_roles:` that is malformed
      sig { overridable.params(text: String, project: T.nilable(ProjectContext), checkout_repo: CheckoutRepo).returns(Resolution) }
      def resolve(text, project:, checkout_repo:)
        return at_address(address_of(text)) if RunnerRole::Address.spelled?(text)

        entry = entry_of(text, project)
        case entry
        when RunnerRole::Declaration
          declared_here(entry, project: T.must(project), checkout_repo: checkout_repo)
        when RunnerRole::Reference
          address = entry.address_for(@lock_reader.call(T.must(project).root))
          read = @loader.load(address)
          Resolution.new(role: read.as_referenced, address: address, ref: read.ref, version: read.version)
        else
          T.absurd(entry)
        end
      end

      # The role as its own project declares it, whichever way `text`
      # spells it: an address or a declaration of the checkout's as
      # `#resolve` answers them; a reference read at the address it
      # aliases and bound as the declaring project's own role — its group
      # at its org, its pins at its series — rather than the shape a lane
      # borrows.
      #
      # @param text [String] the `--role` value: an address, or a name
      # @param project [ProjectContext, nil] the enclosing checkout; nil outside one
      # @param checkout_repo [Proc] the checkout's "owner/repo"
      # @return [Resolution]
      # @raise [Dev::RunnerRole::Address::MalformedAddressError] a spelling that names a repo but is not an address
      # @raise [PinnedRoleError] an address in the pinned form, which the runner verbs do not read
      # @raise [UndeclaredRoleError] a name the checkout does not state, or a name outside a checkout
      # @raise [Dev::RunnerRole::DeclarationError] a declaration pins workflows and its project keeps no semver VERSION
      # @raise [RoleAddressLoader::NoSeriesError] an address of a project with no series tag to read at
      # @raise [RoleAddressLoader::QueryError] an address whose dev.yml cannot be read
      # @raise [RoleAddressLoader::NotDeclaredError] an address the project does not declare
      # @raise [RunnerRoleParser::RunnerRoleError] a declaring project's `runner_roles:` that is malformed
      sig { overridable.params(text: String, project: T.nilable(ProjectContext), checkout_repo: CheckoutRepo).returns(Resolution) }
      def declaring(text, project:, checkout_repo:)
        return at_address(address_of(text)) if RunnerRole::Address.spelled?(text)

        entry = entry_of(text, project)
        case entry
        when RunnerRole::Declaration
          declared_here(entry, project: T.must(project), checkout_repo: checkout_repo)
        when RunnerRole::Reference
          at_address(entry.address)
        else
          T.absurd(entry)
        end
      end

      private

      # The address `--role` spells, in the form the runner verbs read: a
      # project's dev.yml at a ref. The pinned form names a role in an
      # archive some lock pins, which no verb here has a lock to find it
      # by — the fleet's plan reads those — so it is refused naming the
      # repo form.
      #
      # @param text [String] the `--role` value, spelled as an address
      # @return [Dev::RunnerRole::Address::AtRepo]
      # @raise [Dev::RunnerRole::Address::MalformedAddressError]
      # @raise [PinnedRoleError]
      sig { params(text: String).returns(RunnerRole::Address::AtRepo) }
      def address_of(text)
        address = RunnerRole::Address.parse(text)
        case address
        when RunnerRole::Address::AtRepo then address
        when RunnerRole::Address::Pinned
          raise PinnedRoleError,
            "--role #{address} names runner role '#{address.name}' in #{address.project}'s pinned roles archive — the fleet's " \
              "plan reads roles there (#{RunnerRole::FLEET_PLAN}); the runner verbs read a role from its project's dev.yml: " \
              "--role owner/#{address.project}:#{address.name}"
        else
          # simplecov:disable — the sealed address has no third form; T.absurd keeps the static proof.
          T.absurd(address)
          # simplecov:enable
        end
      end

      # The checkout's `runner_roles:` entry of that name.
      #
      # @param name [String]
      # @param project [ProjectContext, nil]
      # @return [Dev::RunnerRole::Entry]
      # @raise [BuiltinRoleError] a builtin's name the checkout does not reference
      # @raise [UndeclaredRoleError] a name the checkout does not state, or a name outside a checkout
      sig { params(name: String, project: T.nilable(ProjectContext)).returns(RunnerRole::Entry) }
      def entry_of(name, project)
        entry = project&.runner_roles&.fetch(name, nil)
        return entry if entry

        if RunnerRole::BUILTIN_NAMES.include?(name)
          raise BuiltinRoleError,
            "runner role '#{name}' is dev's builtin #{name} role, declared by no dev.yml — its labels are the pool's: " \
              "`dev runner register --role #{name} --labels <labels>` (with --org --group <group> for a pool at the org)"
        end

        raise UndeclaredRoleError,
          "runner role '#{name}' is not declared in #{project ? "this checkout's" : "a"} dev.yml — declare it once " \
            "(runner_roles: { #{name}: { labels: [...] } }), reference the project that declares it " \
            "(#{name}: { from: owner/repo }), or address it there (--role owner/repo:#{name})"
      end

      # A declaration of the checkout's own, bound to its repo at the
      # series its tree declares; its address is the checkout's, its
      # version the tree's.
      #
      # @param entry [Dev::RunnerRole::Declaration]
      # @param project [ProjectContext]
      # @param checkout_repo [Proc]
      # @return [Resolution]
      # @raise [Dev::RunnerRole::DeclarationError]
      sig { params(entry: RunnerRole::Declaration, project: ProjectContext, checkout_repo: CheckoutRepo).returns(Resolution) }
      def declared_here(entry, project:, checkout_repo:)
        repo = checkout_repo.call
        version = Lifecycle::ProjectVersion.declared(project.root)
        role = entry.bind(repo: repo, version: version)
        Resolution.new(role: role, address: RunnerRole::Address::AtRepo.new(repo: repo, name: entry.name), ref: nil, version: version)
      end

      # @param address [Dev::RunnerRole::Address::AtRepo]
      # @return [Resolution] the project's own role, bound at the address
      sig { params(address: RunnerRole::Address::AtRepo).returns(Resolution) }
      def at_address(address)
        read = @loader.load(address)
        Resolution.new(role: read.bind, address: address, ref: read.ref, version: read.version)
      end
    end
  end
end

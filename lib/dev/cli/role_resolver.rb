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
    # is refused naming the three ways to state it.
    #
    # The answer carries the address and the ref read (Resolution), which
    # the registration record keeps (SlotRegistration#role_address,
    # #role_ref) so a slot is held against the same declaration wherever
    # status runs.
    class RoleResolver
      extend T::Sig

      # `--role` names a role the enclosing checkout's dev.yml does not
      # state, or a bare name outside a checkout. An ArgumentError: a
      # usage refusal at the CLI boundary.
      class UndeclaredRoleError < ArgumentError; end

      # What `--role` resolved to: the role as declared (bound to its
      # project, or as a lane's shape), the address it is declared at, and
      # the ref it was read at — nil for a declaration read from the
      # checkout's tree. A build host, declared nowhere, has no address
      # (RunnerRegisterCommand builds that case).
      class Resolution < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :role, RunnerRole
        const :address, T.nilable(RunnerRole::Address)
        const :ref, T.nilable(String)

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [role, address, ref]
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
      # @raise [UndeclaredRoleError] a name the checkout does not state, or a name outside a checkout
      # @raise [Dev::RunnerRole::DeclarationError] a declaration pins workflows and its project keeps no semver VERSION
      # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError] a reference whose project the lock pins at a version of no series
      # @raise [RoleAddressLoader::NoSeriesError] an address of a project with no series tag to read at
      # @raise [RoleAddressLoader::QueryError] an address whose dev.yml cannot be read
      # @raise [RoleAddressLoader::NotDeclaredError] an address the project does not declare
      # @raise [RunnerRoleParser::RunnerRoleError] a declaring project's `runner_roles:` that is malformed
      sig { params(text: String, project: T.nilable(ProjectContext), checkout_repo: CheckoutRepo).returns(Resolution) }
      def resolve(text, project:, checkout_repo:)
        return at_address(RunnerRole::Address.parse(text)) if RunnerRole::Address.spelled?(text)

        entry = project&.runner_roles&.fetch(text, nil)
        unless entry
          raise UndeclaredRoleError,
            "runner role '#{text}' is not declared in #{project ? "this checkout's" : "a"} dev.yml — declare it once " \
              "(runner_roles: { #{text}: { labels: [...] } }), reference the project that declares it " \
              "(#{text}: { from: owner/repo }), or address it there (--role owner/repo:#{text})"
        end

        case entry
        when RunnerRole::Declaration
          repo = checkout_repo.call
          role = entry.bind(repo: repo, version: Lifecycle::ProjectVersion.declared(T.must(project).root))
          Resolution.new(role: role, address: RunnerRole::Address.new(repo: repo, name: text), ref: nil)
        when RunnerRole::Reference
          address = entry.address_for(@lock_reader.call(T.must(project).root))
          read = @loader.load(address)
          Resolution.new(role: read.as_referenced, address: address, ref: read.ref)
        else
          T.absurd(entry)
        end
      end

      private

      # @param address [Dev::RunnerRole::Address]
      # @return [Resolution] the project's own role, bound at the address
      sig { params(address: RunnerRole::Address).returns(Resolution) }
      def at_address(address)
        read = @loader.load(address)
        Resolution.new(role: read.bind, address: address, ref: read.ref)
      end
    end
  end
end

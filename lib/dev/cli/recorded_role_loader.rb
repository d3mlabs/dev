# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"

require "dev/cli/role_address_loader"
require "dev/cli/runner_role_parser"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/lifecycle/project_version"
require "dev/runner_role"
require "dev/runner_status"
require "dev/slot_registration"
require "dev/value_equality"

module Dev
  module Cli
    # The roles a slot's registration record names (RunnerStatus::
    # RecordedRoles), two ways. The recorded **checkout**'s `dev.yml`,
    # read at the path the record keeps: its declarations bound to the
    # record's repo — gh is not asked; the record spells the repo — at the
    # checkout's series, and its references read at the addresses they
    # alias (RoleAddressLoader) at the series the checkout's lock pins
    # each declaring project at (RunnerRole::Reference#address_for), bound
    # as the declaring projects' own roles. And the recorded **address**
    # (SlotRegistration#role_address, at #role_ref): the declaration the
    # slot was enrolled against, read where the record says and bound as
    # the project's own — what holds a slot registered by address, from no
    # checkout, against the released contract wherever status runs. The
    # checkout speaks first for a name both state. Every read of GitHub —
    # a reference, an address — is made only when asked to (`remote:`),
    # since `--check` reads the host alone. A record from outside any
    # checkout naming no address, or one whose checkout is gone or
    # unreadable, declares no roles; such a slot is known by its pool.
    class RecordedRoleLoader
      extend T::Sig
      include Dev::RunnerStatus::RecordedRoles
      include Dev::ValueEquality::Derived

      DEV_YML = "dev.yml"

      # @param role_address_loader [RoleAddressLoader] reads a role's declaration at its address
      # @param parser [RunnerRoleParser] the `runner_roles:` grammar
      sig { params(role_address_loader: RoleAddressLoader, parser: RunnerRoleParser).void }
      def initialize(role_address_loader: RoleAddressLoader.new, parser: RunnerRoleParser.new)
        @role_address_loader = role_address_loader
        @parser = parser
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@role_address_loader, @parser]
      end

      # @param registration [Dev::SlotRegistration] the slot's record
      # @param remote [Boolean] whether declarations are read from GitHub — the checkout's references, the record's address
      # @return [Hash{String => Dev::RunnerRole}] by name; empty when nothing recorded declares a role
      # @raise [Dev::RunnerRole::DeclarationError] a declaration pins workflows and its project keeps no semver VERSION
      # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError] a reference whose project the lock pins at a version of no series
      # @raise [RunnerRoleParser::RunnerRoleError] a `runner_roles:` that is malformed
      # @raise [RoleAddressLoader::QueryError] a recorded address whose dev.yml cannot be read
      # @raise [RoleAddressLoader::NotDeclaredError] a recorded address the project no longer declares
      sig { override.params(registration: SlotRegistration, remote: T::Boolean).returns(T::Hash[String, RunnerRole]) }
      def roles_of(registration, remote:)
        roles = checkout_roles(registration, remote: remote)
        address = registration.role_address
        return roles if address.nil? || !remote || roles.key?(address.name)

        case address
        when RunnerRole::Address::AtRepo
          ref = registration.role_ref
          roles.merge(address.name => @role_address_loader.load(ref ? address.at(ref) : address).bind)
        when RunnerRole::Address::Pinned
          # A slot a fleet deploy enrolled (plans#105) names its role in the
          # fleet's pinned archive, which this host has no lock to find;
          # the fleet's record is where such a slot is held. Known by its
          # pool here, as a slot with no address is.
          roles
        else
          # simplecov:disable — the sealed address has no third form; T.absurd keeps the static proof.
          T.absurd(address)
          # simplecov:enable
        end
      end

      private

      # The recorded checkout's roles, as its dev.yml states them.
      #
      # @param registration [Dev::SlotRegistration]
      # @param remote [Boolean] whether its references are read
      # @return [Hash{String => Dev::RunnerRole}] empty when the checkout declares none, or is not there to read
      sig { params(registration: SlotRegistration, remote: T::Boolean).returns(T::Hash[String, RunnerRole]) }
      def checkout_roles(registration, remote:)
        checkout = registration.checkout
        return {} unless checkout

        root = Pathname.new(checkout)
        dev_yml = root.join(DEV_YML)
        return {} unless dev_yml.readable?

        yaml = YAML.load_file(dev_yml)
        entries = @parser.parse_all(yaml.is_a?(Hash) ? yaml["runner_roles"] : nil)
        version = Lifecycle::ProjectVersion.declared(root)
        # The lock, read once and only when a reference needs the series
        # it pins the declaring project at.
        pins = T.let(nil, T.nilable(T::Array[Deps::Dependency]))
        entries.each_with_object({}) do |(name, entry), roles|
          case entry
          when RunnerRole::Declaration
            roles[name] = entry.bind(repo: registration.repo, version: version)
          when RunnerRole::Reference
            next unless remote

            pins ||= Deps::LockfileStore.new(dir: root).read.pins
            roles[name] = @role_address_loader.load(entry.address_for(pins)).bind
          end
        end
      end
    end
  end
end

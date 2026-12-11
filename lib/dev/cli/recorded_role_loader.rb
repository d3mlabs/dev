# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"

require "dev/cli/referenced_role_loader"
require "dev/cli/runner_role_parser"
require "dev/deps/lockfile_store"
require "dev/lifecycle/project_version"
require "dev/runner_role"
require "dev/runner_status"
require "dev/slot_registration"
require "dev/value_equality"

module Dev
  module Cli
    # The roles a slot's recorded checkout declares (RunnerStatus::
    # RecordedRoles): `dev.yml` read at the path the registration record
    # keeps, its declarations bound to the record's repo — gh is not asked;
    # the record spells the repo — at the checkout's series, and its
    # references read from their declaring repos at the versions the
    # checkout's lock pins, when asked to. A record from outside any
    # checkout, or one whose checkout is gone or unreadable, declares no
    # roles; such a slot is known by its pool.
    class RecordedRoleLoader
      extend T::Sig
      include Dev::RunnerStatus::RecordedRoles
      include Dev::ValueEquality::Derived

      DEV_YML = "dev.yml"

      # @param referenced_role_loader [ReferencedRoleLoader] reads a referenced role's declaration from its repo
      # @param parser [RunnerRoleParser] the `runner_roles:` grammar
      sig { params(referenced_role_loader: T.untyped, parser: RunnerRoleParser).void }
      def initialize(referenced_role_loader: ReferencedRoleLoader.new, parser: RunnerRoleParser.new)
        @referenced_role_loader = referenced_role_loader
        @parser = parser
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@referenced_role_loader, @parser]
      end

      # @param registration [Dev::SlotRegistration] the slot's record
      # @param references [Boolean] whether the checkout's references are resolved (a read of GitHub)
      # @return [Hash{String => Dev::RunnerRole}] by name; empty when the checkout declares none, or is not there to read
      # @raise [Dev::RunnerRole::DeclarationError] a declaration pins workflows and the checkout keeps no semver VERSION
      # @raise [RunnerRoleParser::RunnerRoleError] the checkout's `runner_roles:` is malformed
      sig { override.params(registration: SlotRegistration, references: T::Boolean).returns(T::Hash[String, RunnerRole]) }
      def roles_of(registration, references:)
        checkout = registration.checkout
        return {} unless checkout

        root = Pathname.new(checkout)
        dev_yml = root.join(DEV_YML)
        return {} unless dev_yml.readable?

        yaml = YAML.load_file(dev_yml)
        entries = @parser.parse_all(yaml.is_a?(Hash) ? yaml["runner_roles"] : nil)
        version = Lifecycle::ProjectVersion.declared(root)
        pins = T.let(nil, T.nilable(T::Array[Deps::Dependency]))
        entries.each_with_object({}) do |(name, entry), roles|
          case entry
          when RunnerRole::Declaration
            roles[name] = entry.bind(repo: registration.repo, version: version)
          when RunnerRole::Reference
            next unless references

            pins ||= Deps::LockfileStore.new(dir: root).read.pins
            roles[name] = @referenced_role_loader.load(entry, pins)
          end
        end
      end
    end
  end
end

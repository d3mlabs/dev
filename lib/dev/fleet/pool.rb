# typed: strict
# frozen_string_literal: true

require "dev/enrolled_runner"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/value_equality"

module Dev
  module Fleet
    # Where an owner runs runners for a role: one entry of the pools file,
    # keyed by dev#1068's family id — `<org>:<group>:<role>` for a pool in
    # an org's runner group, `<owner/repo>:<role>` for a repo's lane or
    # build host — with what the owner decides about it and nothing the
    # role's author does. The role itself is either **pinned** (`role:
    # <project>:<name>`, read from the roles archive the fleet's lock pins
    # from that project) or **builtin** (one of dev's own,
    # RunnerRole::BUILTIN_NAMES, with the pool's `labels: […]`: a build
    # host — what `register --org --labels … --group …` once declared by
    # hand — or the confined agent, `role: agent`). `repos:` is the
    # group's selection, `visibility:` its GitHub visibility, `hosts:`
    # which machines carry the pool and with how many slots each.
    #
    # Owns what one pool can say. The role's version is the lock's, so an
    # address naming one is refused; the family's role segment is the
    # role's name, so a `role:` of another name — or a builtin's labels
    # under a key that is no builtin's name — is refused; a builtin's
    # labels are the pool's alone, so none is refused; a repo-scoped pool
    # joins no group, so it takes no `repos:` and no `visibility:`; a
    # group every repo may use has no selection to write; a pool is on a
    # host or it is not a pool. What spans pools — a host named under no
    # `hosts:` line, two pools in one group disagreeing on its visibility
    # — is PoolsFile's.
    class Pool
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A family id that names no family (a prefix, or one slot).
      class NotAFamilyError < ArgumentError; end

      # `role:` carries `@<version>`: the version is the lock's to say.
      class RoleVersionError < ArgumentError; end

      # The pool's key is not its role's name: a pinned role of another
      # name, or a builtin under a key that is not its name.
      class RoleNameError < ArgumentError; end

      # `labels:` empty, not strings, or naming one twice.
      class LabelsError < ArgumentError; end

      # `repos:` where it cannot be (a repo-scoped pool, an open group),
      # a repo that is not `owner/repo`, one of another owner than the
      # pool's org, or one named twice.
      class ReposError < ArgumentError; end

      # `visibility:` that is not one GitHub knows, or `all` on a
      # repo-scoped pool, which joins no group.
      class VisibilityError < ArgumentError; end

      # `hosts:` naming no host, or a slot count that is not a positive integer.
      class HostsError < ArgumentError; end

      # What a pool says its role is: pinned from a roles archive, or one
      # of dev's builtins. Sealed, so the planner matches exhaustively.
      class Role
        extend T::Sig
        extend T::Helpers
        include Dev::ValueEquality::Derived
        abstract!
        sealed!

        # The declaration as the pools file spells it, for a message.
        sig { abstract.returns(String) }
        def to_s; end

        # `role: <project>:<name>` — a role the fleet's lock pins through
        # the project's roles archive (RunnerRole::Address::Pinned).
        class Pinned < Role
          extend T::Sig

          sig { returns(RunnerRole::Address::Pinned) }
          attr_reader :address

          # @param address [Dev::RunnerRole::Address::Pinned]
          sig { params(address: RunnerRole::Address::Pinned).void }
          def initialize(address:)
            @address = address
          end

          sig { override.returns(String) }
          def to_s
            "role: #{@address}"
          end

          # @return [Array] the members that constitute identity
          sig { override.returns(T::Array[T.anything]) }
          def equality_members
            [@address]
          end
        end

        # One of dev's own roles (RunnerRole::BUILTIN_NAMES) with the
        # labels written in the pool: `labels: […]` alone is the build
        # host, a human-made pool; `role: agent` with `labels: […]` the
        # confined agent.
        class Builtin < Role
          extend T::Sig

          # The builtin's name: RunnerRole::BUILD_HOST_NAME or RunnerRole::AGENT_NAME.
          sig { returns(String) }
          attr_reader :name

          sig { returns(T::Array[String]) }
          attr_reader :labels

          # @param name [String]
          # @param labels [Array<String>]
          sig { params(name: String, labels: T::Array[String]).void }
          def initialize(name:, labels:)
            @name = name
            @labels = T.let(labels.dup.freeze, T::Array[String])
          end

          # The shortest spelling the pools file takes: the build host's
          # name goes without saying, every other builtin is named.
          sig { override.returns(String) }
          def to_s
            labels = "labels: [#{@labels.join(", ")}]"
            @name == RunnerRole::BUILD_HOST_NAME ? labels : "role: #{@name}, #{labels}"
          end

          # @return [Array] the members that constitute identity
          sig { override.returns(T::Array[T.anything]) }
          def equality_members
            [@name, @labels]
          end
        end
      end

      sig { returns(RunnerFamily::Id) }
      attr_reader :id

      sig { returns(Role) }
      attr_reader :role

      # The repos the group selects, "owner/repo" each; empty for a group
      # selecting none yet, and for a repo-scoped pool.
      sig { returns(T::Array[String]) }
      attr_reader :repos

      # The group's visibility, GitHub's spelling (RunnerGroupContract).
      sig { returns(String) }
      attr_reader :visibility

      # Slots per host, by host name, in declaration order.
      sig { returns(T::Hash[String, Integer]) }
      attr_reader :hosts

      # @param id [Dev::RunnerFamily::Id] the family the pool is
      # @param role [Role]
      # @param hosts [Hash{String => Integer}] slots per host
      # @param repos [Array<String>]
      # @param visibility [String] RunnerGroupContract::SELECTED unless said
      # @raise [NotAFamilyError]
      # @raise [RoleVersionError]
      # @raise [RoleNameError]
      # @raise [LabelsError]
      # @raise [ReposError]
      # @raise [VisibilityError]
      # @raise [HostsError]
      sig do
        params(id: RunnerFamily::Id, role: Role, hosts: T::Hash[String, Integer], repos: T::Array[String], visibility: String).void
      end
      def initialize(id:, role:, hosts:, repos: [], visibility: RunnerGroupContract::SELECTED)
        raise NotAFamilyError, "pool #{id}: a pool is a family — #{RunnerFamily::Id::SHAPE}" unless id.family?

        @id = id
        @role = role
        @hosts = T.let(hosts.dup.freeze, T::Hash[String, Integer])
        @repos = T.let(repos.dup.freeze, T::Array[String])
        @visibility = visibility
        validate_role!
        validate_visibility!
        validate_repos!
        validate_hosts!
      end

      # Whether the pool sits in an org's runner group rather than at a repo.
      sig { returns(T::Boolean) }
      def org_scoped?
        @id.org_scoped?
      end

      # The pool's group, as a prefix id (`d3mlabs:ai-flow`); nil for a
      # repo-scoped pool.
      #
      # @return [Dev::RunnerFamily::Id, nil]
      sig { returns(T.nilable(RunnerFamily::Id)) }
      def group
        @id.group_prefix
      end

      # Whether every repo in the org may use the group.
      sig { returns(T::Boolean) }
      def open?
        @visibility == RunnerGroupContract::ALL
      end

      # The pool as a message names it: its id.
      sig { returns(String) }
      def to_s
        @id.to_s
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@id, @role, @repos, @visibility, @hosts]
      end

      private

      # @return [void]
      # @raise [RoleVersionError]
      # @raise [RoleNameError]
      # @raise [LabelsError]
      sig { void }
      def validate_role!
        role = @role
        case role
        when Role::Pinned then validate_pinned!(role)
        when Role::Builtin then validate_builtin!(role)
        else
          # simplecov:disable — the sealed role has no third form; T.absurd keeps the static proof.
          T.absurd(role)
          # simplecov:enable
        end
      end

      # @param role [Role::Pinned]
      # @return [void]
      # @raise [RoleVersionError]
      # @raise [RoleNameError]
      sig { params(role: Role::Pinned).void }
      def validate_pinned!(role)
        address = role.address
        if address.ref
          raise RoleVersionError,
            "pool #{@id}: `#{role}` names a version — the version is the lock's (dependencies.rb pins #{address.project}, " \
              "`dev deps update` moves it); write `role: #{address.without_ref}`"
        end
        return if address.name == @id.role

        raise RoleNameError,
          "pool #{@id}: `#{role}` is the role '#{address.name}', but the pool is keyed '#{@id.role}' — a pool's key is its role's " \
            "name, the family's role segment on every host; key it `#{address.name}:`"
      end

      # A builtin's pool is keyed by the builtin's name, as a pinned role's
      # is by the role's.
      #
      # @param role [Role::Builtin]
      # @return [void]
      # @raise [RoleNameError]
      # @raise [LabelsError]
      sig { params(role: Role::Builtin).void }
      def validate_builtin!(role)
        unless RunnerRole::BUILTIN_NAMES.include?(role.name)
          raise RoleNameError, "pool #{@id}: `#{role}` names no builtin role — dev's are #{RunnerRole::BUILTIN_NAMES.join(" and ")}"
        end
        unless @id.role == role.name
          raise RoleNameError,
            "pool #{@id}: `#{role}` is dev's builtin '#{role.name}' (`labels:` alone is a #{RunnerRole::BUILD_HOST_NAME}'s; the confined " \
              "agent is `role: #{RunnerRole::AGENT_NAME}` with `labels:`), but the pool is keyed '#{@id.role}' — a pool's key is its role's " \
              "name, the family's role segment on every host; key it `#{role.name}:`, or a role of another name is a project's to " \
              "declare and publish (`role: <project>:#{@id.role}`)"
        end
        raise LabelsError, "pool #{@id}: `labels:` names no label — a runner advertises at least one" if role.labels.empty?
        if role.labels.any? { |label| label.strip.empty? }
          raise LabelsError, "pool #{@id}: `labels:` holds an empty label"
        end

        duplicates = role.labels.tally.select { |_label, count| count > 1 }.keys
        return if duplicates.empty?

        raise LabelsError, "pool #{@id}: `labels:` names #{duplicates.join(", ")} more than once"
      end

      # @return [void]
      # @raise [VisibilityError]
      sig { void }
      def validate_visibility!
        unless RunnerGroupContract::VISIBILITIES.include?(@visibility)
          raise VisibilityError,
            "pool #{@id}: `visibility: #{@visibility}` — one of #{RunnerGroupContract::VISIBILITIES.join(" | ")}"
        end
        return if org_scoped? || !open?

        raise VisibilityError,
          "pool #{@id}: `visibility: #{RunnerGroupContract::ALL}` on a repo-scoped pool — a repo's runners join no group, and " \
            "reach that repo alone"
      end

      # @return [void]
      # @raise [ReposError]
      sig { void }
      def validate_repos!
        return if @repos.empty?

        unless org_scoped?
          raise ReposError,
            "pool #{@id}: `repos:` on a repo-scoped pool — a repo's runners reach that repo alone; a pool several repos use " \
              "is an org's (`<org>: <group>: #{@id.role}:`)"
        end
        if open?
          raise ReposError,
            "pool #{@id}: `repos:` beside `visibility: #{RunnerGroupContract::ALL}` — a group every repo at #{@id.org} may use " \
              "has no selection to write; drop one"
        end

        @repos.each { |repo| validate_repo!(repo) }
        duplicates = @repos.tally.select { |_repo, count| count > 1 }.keys
        return if duplicates.empty?

        raise ReposError, "pool #{@id}: `repos:` names #{duplicates.join(", ")} more than once"
      end

      # @param repo [String] one `repos:` entry
      # @return [void]
      # @raise [ReposError] not `owner/repo`, or another owner's
      sig { params(repo: String).void }
      def validate_repo!(repo)
        # The one owner/repo check dev has; the runner it derives is not
        # wanted, the refusal is.
        EnrolledRunner.for(repo)
        return if T.must(repo.split("/").first).casecmp?(@id.org)

        raise ReposError,
          "pool #{@id}: `repos:` names #{repo}, which is not #{@id.org}'s — a runner group selects repos of its own org"
      rescue EnrolledRunner::MalformedRepoError => e
        raise ReposError, "pool #{@id}: `repos:` #{e.message}"
      end

      # @return [void]
      # @raise [HostsError]
      sig { void }
      def validate_hosts!
        raise HostsError, "pool #{@id}: `hosts:` names no host — a pool is slots on a host (`hosts: { JPSFF: 3 }`)" if @hosts.empty?

        @hosts.each do |host, slots|
          next if slots >= 1

          raise HostsError, "pool #{@id}: `hosts: { #{host}: #{slots} }` — a host carries one slot or more"
        end
      end
    end
  end
end

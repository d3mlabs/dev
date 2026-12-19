# typed: strict
# frozen_string_literal: true

require "yaml"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/value_equality"
require "dev/wsl_config"
require_relative "host"
require_relative "pool"
require_relative "pools_file"

module Dev
  module Fleet
    # Parses a pools file into its PoolsFile — the file boundary of the
    # fleet, as RunnerRoleParser is the dev.yml boundary for roles. The
    # file is a mapping nested by dev#1068's id path, and its depth says
    # what each key is:
    #
    #   d3mlabs:                       # an org: its pools sit in runner groups
    #     ai-flow:                     #   a group
    #       agent:                     #     a role → the pool d3mlabs:ai-flow:agent
    #         role: ai-flow:agent      #       from the roles archive the lock pins from `ai-flow`
    #         repos: [d3mlabs/dev]     #       the group's selection
    #         hosts: { JPSFF: 3 }      #       slots per host
    #     ue-hosted:
    #       build-host:
    #         labels: [ue-hosted]      #       an inline role: a human-made pool
    #         hosts: { JPSFF: 1 }
    #   d3mlabs/cellbound-3d:          # a repo: its pools join no group
    #     build-host:                  #   a role → the pool d3mlabs/cellbound-3d:build-host
    #       labels: [cellbound-3d]
    #       hosts: { JPSFF: 1 }
    #   hosts:                         # every host a pool names, with its facts
    #     JPSFF: { wsl_memory: 48GB }
    #     mac1: {}
    #
    # Coerced here: `role:` through the address grammar (the pinned form
    # alone — a repo address is refused, since a pool's role is read from
    # the lock, never from GitHub), `labels:` and `repos:` as lists of
    # strings, `visibility:` as GitHub's word, `hosts:` as name → slots,
    # a host's `wsl_memory:` as WSL spells it (WslConfig). What one pool
    # can say is Pool's and what spans pools is PoolsFile's; both surface
    # from their constructors.
    #
    # Stateless: reusable across files, inputs arrive as method arguments.
    class PoolsParser
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The file is not a pools file: not a mapping, a level that is not a
      # mapping, a key the grammar does not know, or a value of the wrong shape.
      class MalformedPoolsFileError < ArgumentError; end

      ROLE_KEY = "role"
      LABELS_KEY = "labels"
      REPOS_KEY = "repos"
      VISIBILITY_KEY = "visibility"
      HOSTS_KEY = "hosts"

      # The keys a pool's mapping may carry.
      POOL_KEYS = T.let([ROLE_KEY, LABELS_KEY, REPOS_KEY, VISIBILITY_KEY, HOSTS_KEY].freeze, T::Array[String])

      Mapping = T.type_alias { T::Hash[T.untyped, T.untyped] }

      # @param text [String] the pools file's bytes
      # @return [PoolsFile]
      # @raise [MalformedPoolsFileError]
      # @raise [Pool::NotAFamilyError, Pool::RoleVersionError, Pool::RoleNameError, Pool::LabelsError,
      #   Pool::ReposError, Pool::VisibilityError, Pool::HostsError] what one pool cannot say
      # @raise [PoolsFile::UndeclaredHostError, PoolsFile::DuplicatePoolError,
      #   PoolsFile::GroupVisibilityConflictError] what the pools cannot say together
      # @raise [Dev::RunnerFamily::Id::MalformedIdError] a key that cannot be an id's segment
      # @raise [Host::InvalidHostError]
      sig { params(text: String).returns(PoolsFile) }
      def parse(text)
        document = load(text)
        hosts = parse_hosts(document.fetch(PoolsFile::HOSTS_KEY, {}))
        pools = document.except(PoolsFile::HOSTS_KEY).flat_map { |scope, body| parse_scope(scope.to_s, body) }
        PoolsFile.new(pools: pools, hosts: hosts)
      end

      # The grammar keeps no state: any two parsers are the same parser.
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        []
      end

      private

      # @param text [String]
      # @return [Hash] the document, a mapping
      # @raise [MalformedPoolsFileError]
      sig { params(text: String).returns(Mapping) }
      def load(text)
        document = YAML.safe_load(text)
        return document if document.is_a?(Hash)

        raise MalformedPoolsFileError,
          "the pools file is a mapping of scopes to pools (`<org>: <group>: <role>:`, `<owner/repo>: <role>:`) and a " \
            "`#{PoolsFile::HOSTS_KEY}:` block, got #{document.inspect}"
      rescue Psych::SyntaxError => e
        raise MalformedPoolsFileError, "the pools file is not YAML: #{e.message}"
      end

      # One scope's subtree: a repo's roles, or an org's groups of roles.
      #
      # @param scope [String] "owner" or "owner/repo"
      # @param body [Object] the value under it
      # @return [Array<Pool>]
      sig { params(scope: String, body: T.untyped).returns(T::Array[Pool]) }
      def parse_scope(scope, body)
        if scope.include?("/")
          mapping(body, at: scope, holds: "its roles (`<role>: { … }`)").flat_map do |role, pool|
            [parse_pool(RunnerFamily::Id.new(scope: scope, role: role.to_s), pool)]
          end
        else
          mapping(body, at: scope, holds: "its runner groups (`<group>: <role>: { … }`)").flat_map do |group, roles|
            mapping(roles, at: "#{scope}: #{group}", holds: "the group's roles (`<role>: { … }`)").map do |role, pool|
              parse_pool(RunnerFamily::Id.new(scope: scope, group: group.to_s, role: role.to_s), pool)
            end
          end
        end
      end

      # @param id [Dev::RunnerFamily::Id] the pool's family id, from its path
      # @param body [Object] the pool's mapping
      # @return [Pool]
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, body: T.untyped).returns(Pool) }
      def parse_pool(id, body)
        pool = mapping(body, at: id.to_s, holds: "the pool (`#{ROLE_KEY}:` or `#{LABELS_KEY}:`, `#{REPOS_KEY}:`, `#{VISIBILITY_KEY}:`, `#{HOSTS_KEY}:`)")
        unknown = pool.keys.map(&:to_s) - POOL_KEYS
        raise MalformedPoolsFileError, "pool #{id}: takes #{POOL_KEYS.join(", ")}, not #{unknown.join(", ")}" unless unknown.empty?

        Pool.new(
          id: id,
          role: parse_role(id, pool),
          hosts: parse_pool_hosts(id, pool[HOSTS_KEY]),
          repos: parse_repos(id, pool[REPOS_KEY]),
          visibility: parse_visibility(id, pool[VISIBILITY_KEY]),
        )
      end

      # `role:` or `labels:`, exactly one.
      #
      # @param id [Dev::RunnerFamily::Id]
      # @param pool [Hash] the pool's mapping
      # @return [Pool::Role]
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, pool: Mapping).returns(Pool::Role) }
      def parse_role(id, pool)
        has_role = pool.key?(ROLE_KEY)
        has_labels = pool.key?(LABELS_KEY)
        if has_role == has_labels
          raise MalformedPoolsFileError,
            "pool #{id}: a pool's role is `#{ROLE_KEY}: <project>:<name>` (from a pinned roles archive) or `#{LABELS_KEY}: […]` " \
              "(inline, a human-made pool) — #{has_role ? "not both" : "one is needed"}"
        end

        has_role ? Pool::Role::Pinned.new(address: parse_address(id, pool[ROLE_KEY])) : Pool::Role::Inline.new(labels: parse_labels(id, pool[LABELS_KEY]))
      end

      # @param id [Dev::RunnerFamily::Id]
      # @param raw [Object] the `role:` value
      # @return [Dev::RunnerRole::Address::Pinned]
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, raw: T.untyped).returns(RunnerRole::Address::Pinned) }
      def parse_address(id, raw)
        unless raw.is_a?(String) && !raw.empty?
          raise MalformedPoolsFileError, "pool #{id}: `#{ROLE_KEY}:` is a role in a pinned roles archive (`#{ROLE_KEY}: ai-flow:agent`), got #{raw.inspect}"
        end

        address = RunnerRole::Address.parse(raw)
        case address
        when RunnerRole::Address::Pinned then address
        when RunnerRole::Address::AtRepo
          raise MalformedPoolsFileError,
            "pool #{id}: `#{ROLE_KEY}: #{raw}` addresses a repo — a pool's role is read from the roles archive the lock pins, " \
              "named by the pin (`#{ROLE_KEY}: #{address.repo.split("/").last}:#{address.name}`), never from GitHub"
        else
          # simplecov:disable — the sealed address has no third form; T.absurd keeps the static proof.
          T.absurd(address)
          # simplecov:enable
        end
      rescue RunnerRole::Address::MalformedAddressError => e
        raise MalformedPoolsFileError, "pool #{id}: `#{ROLE_KEY}:` #{e.message}"
      end

      # @param id [Dev::RunnerFamily::Id]
      # @param raw [Object] the `labels:` value
      # @return [Array<String>]
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, raw: T.untyped).returns(T::Array[String]) }
      def parse_labels(id, raw)
        return raw if raw.is_a?(Array) && raw.all?(String)

        raise MalformedPoolsFileError, "pool #{id}: `#{LABELS_KEY}:` is a list of labels (`#{LABELS_KEY}: [ue-hosted]`), got #{raw.inspect}"
      end

      # @param id [Dev::RunnerFamily::Id]
      # @param raw [Object] the `repos:` value; absent is none
      # @return [Array<String>]
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, raw: T.untyped).returns(T::Array[String]) }
      def parse_repos(id, raw)
        return [] if raw.nil?
        return raw if raw.is_a?(Array) && raw.all?(String)

        raise MalformedPoolsFileError, "pool #{id}: `#{REPOS_KEY}:` is a list of owner/repo (`#{REPOS_KEY}: [d3mlabs/dev]`), got #{raw.inspect}"
      end

      # @param id [Dev::RunnerFamily::Id]
      # @param raw [Object] the `visibility:` value; absent is `selected`
      # @return [String]
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, raw: T.untyped).returns(String) }
      def parse_visibility(id, raw)
        return RunnerGroupContract::SELECTED if raw.nil?
        return raw if raw.is_a?(String)

        raise MalformedPoolsFileError,
          "pool #{id}: `#{VISIBILITY_KEY}:` is one of #{RunnerGroupContract::VISIBILITIES.join(" | ")}, got #{raw.inspect}"
      end

      # @param id [Dev::RunnerFamily::Id]
      # @param raw [Object] the pool's `hosts:` value
      # @return [Hash{String => Integer}] slots per host
      # @raise [MalformedPoolsFileError]
      sig { params(id: RunnerFamily::Id, raw: T.untyped).returns(T::Hash[String, Integer]) }
      def parse_pool_hosts(id, raw)
        unless raw.is_a?(Hash)
          raise MalformedPoolsFileError, "pool #{id}: `#{HOSTS_KEY}:` is a mapping of host to slots (`#{HOSTS_KEY}: { JPSFF: 3 }`), got #{raw.inspect}"
        end

        raw.to_h do |host, slots|
          unless slots.is_a?(Integer)
            raise MalformedPoolsFileError, "pool #{id}: `#{HOSTS_KEY}: { #{host}: #{slots.inspect} }` — slots are a whole number"
          end

          [host.to_s, slots]
        end
      end

      # The `hosts:` block: each host's line, its facts.
      #
      # @param raw [Object] the block's value; absent is no host
      # @return [Array<Host>]
      # @raise [MalformedPoolsFileError]
      # @raise [Host::InvalidHostError]
      sig { params(raw: T.untyped).returns(T::Array[Host]) }
      def parse_hosts(raw)
        mapping(raw, at: PoolsFile::HOSTS_KEY, holds: "each host's facts (`<name>: { wsl_memory: 48GB }`, `<name>: {}` for none)").map do |name, facts|
          name = name.to_s
          facts = mapping(facts, at: "#{PoolsFile::HOSTS_KEY}: #{name}", holds: "the host's facts (`{ wsl_memory: 48GB }`, `{}` for none)")
          unknown = facts.keys.map(&:to_s) - Host::FACT_KEYS
          unless unknown.empty?
            raise MalformedPoolsFileError, "host #{name}: takes #{Host::FACT_KEYS.join(", ")}, not #{unknown.join(", ")}"
          end

          Host.new(name: name, wsl_memory_gib: parse_wsl_memory(name, facts[Host::WSL_MEMORY_KEY]))
        end
      end

      # @param name [String] the host
      # @param raw [Object] the `wsl_memory:` value; absent is none
      # @return [Integer, nil] whole GiB
      # @raise [MalformedPoolsFileError]
      sig { params(name: String, raw: T.untyped).returns(T.nilable(Integer)) }
      def parse_wsl_memory(name, raw)
        return nil if raw.nil?
        raise MalformedPoolsFileError, "host #{name}: `#{Host::WSL_MEMORY_KEY}:` is a size as WSL spells it (`48GB`), got #{raw.inspect}" unless raw.is_a?(String)

        WslConfig.parse_memory(raw)
      rescue WslConfig::MalformedValueError => e
        raise MalformedPoolsFileError, "host #{name}: `#{Host::WSL_MEMORY_KEY}:` #{e.message}"
      end

      # @param raw [Object]
      # @param at [String] the path, for the message
      # @param holds [String] what the mapping holds, for the message
      # @return [Hash]
      # @raise [MalformedPoolsFileError]
      sig { params(raw: T.untyped, at: String, holds: String).returns(Mapping) }
      def mapping(raw, at:, holds:)
        return raw if raw.is_a?(Hash)

        raise MalformedPoolsFileError, "#{at}: is a mapping of #{holds}, got #{raw.inspect}"
      end
    end
  end
end

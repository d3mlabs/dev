# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/cli/role_resolver"
require "dev/enrolled_runner"
require "dev/operator_access"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_groups"
require "dev/runner_host"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/runner_user"
require "dev/ui"

module Dev
  module Cli
    module Builtins
      # `dev runner grant [<owner/repo>] [<org>:<group> | --role <address>] [--revoke]`:
      # a repository's access to a runner group — the one act of the
      # runner family that is a repo's and not a host's. No host is
      # converged and no slot enrolled; the command runs from anywhere.
      #
      #   dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent   # the repo may use ai-flow's agent pool
      #   dev runner grant d3mlabs/homebrew-d3mlabs d3mlabs:builders              # the repo may use a human's pool
      #   dev runner grant                                  # from a checkout referencing one role: this repo, that role
      #   dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent --revoke
      #
      # The group is addressed one of two ways. `--role` names a declared
      # role (RoleResolver#declaring): an address, read from the declaring
      # project's dev.yml at its series tag; a name the checkout declares;
      # or a name it references (`from:`), read at the address the
      # reference aliases — the pool the lane's `from:` names, which is why
      # a checkout referencing exactly one role needs no `--role` at all.
      # The group is then the declaring project's org's, and must exist:
      # the pool is its owner's to make — the fleet's, which pins it from
      # its pools file (plans#105) — and `dev runner register --role
      # <address>` on a host admits the declaring project. A group id
      # (`<org>:<group>`, the prefix of a family id — RunnerFamily::Id —
      # as `dev runner status` titles it) names a runner group directly: a
      # human's pool (`register --org --labels … --group <name>`), which
      # no dev.yml declares, so nothing else can address it; the repo is
      # the org's. The repo defaults to the enclosing checkout's. Either
      # way `grant` admits (or, `--revoke`, excludes) through the one
      # place the public-repo rule lives (RunnerGroups#admit!: a public
      # repo may use a pinned group alone — a fleet's group is pinned by
      # its pools file, a human's rarely is). The operator's login is
      # probed first — the org's runner groups, an org admin's — before
      # anything is read or written. `--group <name>`, the group's former
      # spelling, is refused naming the id (one release). The operator's
      # view is docs/runners.md.
      class RunnerGrantCommand < BuiltinCommand
        extend T::Sig

        # No `<owner/repo>` was given and there is no checkout to derive
        # one from. An ArgumentError: a usage refusal at the CLI boundary.
        class UnnamedRepoError < ArgumentError; end

        # Neither `--role` nor a group id was given and the checkout names
        # no single role to default to: none referenced, several, or no
        # checkout at all.
        class UnnamedRoleError < ArgumentError; end

        # `--role` and a group id were both given: one group, two
        # spellings, and nothing to say which wins.
        class RoleAndGroupError < ArgumentError; end

        # `--group <name>` was given: the group is spelled as an id now,
        # `<org>:<group>`, in the positionals.
        class GroupFlagRetiredError < ArgumentError; end

        # A positional with `:` that is not a group's id — a family's, a
        # slot's, a repo-scoped one: grant takes a group.
        class NotAGroupIdError < ArgumentError; end

        # The repository is not the group's org's: an org's group selects
        # the org's own repositories alone.
        class RepoNotInOrgError < ArgumentError; end

        # The role sits in no runner group: its slots are its repo's own,
        # and a repo's runners take jobs from that repo alone — there is
        # no access to grant.
        class UngroupedRoleError < ArgumentError; end

        # The org the group would be at is a user account's — the
        # declaring project's under `--role`, the id's under a group id: a
        # user account has no runner groups, so the group cannot exist.
        class UserAccountError < ArgumentError; end

        # The group the role declares does not exist at the org: the pool
        # is not made yet. A RuntimeError so the CLI boundary prints the
        # message and exits 1.
        class PoolNotRegisteredError < RuntimeError; end

        ROLE_FLAG = "--role"
        # Retired: declared so the parser accepts it and `call` refuses it
        # by name, rather than the vocabulary's generic unknown-flag error.
        GROUP_FLAG = "--group"
        REVOKE_FLAG = "--revoke"

        # Answers "owner/repo" for the enclosing checkout; the gh boundary
        # behind the positional's default.
        RepoResolver = T.type_alias { T.proc.returns(String) }

        # A runner group as GitHub records it, with the org holding it —
        # what the grant writes to, however the flags addressed it.
        class Pool < T::Struct
          const :org, String
          const :group, RunnerRegistry::Group
        end

        # What the positionals name: the repo, when given, and the group
        # id, when given.
        class Named < T::Struct
          const :repo, T.nilable(String)
          const :group_id, T.nilable(Dev::RunnerFamily::Id)
        end

        # @param registry [#group, #repository, #group_repositories, #select_group_repositories!, #update_group!]
        #   the GitHub boundary; T.untyped so tests fake it
        # @param groups [Dev::RunnerGroups, nil] the org's runner groups, over the same registry
        # @param refresher [Proc] how the operator's login is widened when the pre-flight offers it
        # @param role_resolver [RoleResolver] what `--role` names
        # @param repo_resolver [Proc] the enclosing checkout's "owner/repo"
        # @param discovery [Dev::RunnerDiscovery] this host's enrollments under the operator's home, for the completions
        # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule's user, whose home the completions also scan; nil off Linux
        sig do
          params(
            registry: T.untyped,
            groups: T.nilable(Dev::RunnerGroups),
            refresher: Dev::OperatorAccess::Refresher,
            role_resolver: RoleResolver,
            repo_resolver: RepoResolver,
            discovery: Dev::RunnerDiscovery,
            runner_user_factory: Dev::RunnerHost::RunnerUserFactory,
          ).void
        end
        def initialize(
          registry: Dev::RunnerRegistry.new,
          groups: nil,
          refresher: Dev::OperatorAccess::DEFAULT_REFRESHER,
          role_resolver: RoleResolver.new,
          repo_resolver: -> { Dev::RunnerSetup.current_repo },
          discovery: Dev::RunnerDiscovery.new,
          runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) }
        )
          super()
          @registry = registry
          @groups = T.let(groups || Dev::RunnerGroups.new(registry: registry), Dev::RunnerGroups)
          @operator_access = T.let(Dev::OperatorAccess.new(registry: registry, refresher: refresher), Dev::OperatorAccess)
          @role_resolver = role_resolver
          @repo_resolver = repo_resolver
          @discovery = discovery
          @runner_user_factory = runner_user_factory
        end

        sig { override.returns(String) }
        def desc
          <<~DESC
            Let a repository use a runner group, or take it out (--revoke)

            An org runner group says which repositories may send it jobs. Grant adds
            one (or removes it); nothing on any host changes, so it runs from anywhere
            — a laptop, no checkout.

              dev runner grant <owner/repo> --role owner/repo:<name>   # a role's pool, from anywhere
              dev runner grant <owner/repo> <org>:<group>              # a human's pool, by its id
              dev runner grant                                        # from a checkout referencing one role

            --role names a declared role, whose group: is its pool: an address
            (d3mlabs/ai-flow:agent, read from that project's dev.yml at its series tag;
            @<ref> reads another) or a name this checkout's dev.yml declares or
            references under runner_roles:. A reference
            (`agent: { from: d3mlabs/ai-flow }`) names the pool its lane borrows from,
            so a checkout referencing exactly one role needs no --role, and the repo
            defaults to the checkout's: bare `dev runner grant` in an adopter's checkout
            is that repo's access to that pool. The pool itself is a host's to make
            (`dev runner register --role <address>`, which also admits the declaring
            project); grant refuses a group the org does not have yet, naming it.

            <org>:<group> names a runner group directly, by its id — the first two
            segments of a family id as `dev runner status` titles its frames
            (d3mlabs:ue-hosted:build-host is the family, d3mlabs:ue-hosted its group):
            a pool a human made in the org's settings and filled with `dev runner
            register --org --labels <set> --group <name>`, which no dev.yml declares.
            The group must exist, and the repository must be the org's. Tab completes
            the groups this host's enrollments sit in. --role and a group id together
            are refused: one group, two spellings. `--group <name>` is this form's
            former spelling and is refused naming it.

            A public repository may only use a group pinned to workflows; a public repo
            into a group the console unpinned — or a human-made one, which usually is
            not pinned — is refused, naming the pin. A group open to every repo
            (`visibility: all`) has nothing to grant and cannot be narrowed here. Your
            gh login needs admin:org at the group's org — probed first, with the
            `gh auth refresh` offered at a terminal. `dev runner status` from the
            repo's checkout reads the access back.
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<owner/repo>] [<org>:<group>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("repo", optional: true, desc: "the repository, owner/repo; default: the enclosing checkout's"),
            Cli::Positional.new(
              "group", optional: true,
              desc: "a runner group by its id, <org>:<group> — the first two segments of a family id as `dev runner status` titles it: " \
                "a human's pool (register --org --labels … --group), which no dev.yml declares; not with #{ROLE_FLAG}",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(ROLE_FLAG, takes_value: true, desc: "the role whose group is granted: an address, owner/repo:<name>[@ref], or a name this checkout's dev.yml declares or references; default: the one role this checkout references (from:)"),
            Cli::Flag.new(GROUP_FLAG, takes_value: true, desc: "retired — the group is its id, <org>:<group>, in the positionals"),
            Cli::Flag.new(REVOKE_FLAG, desc: "take the repository out of the group's selection instead"),
          ]
        end

        # What the group positional can be, from discovery alone (offline;
        # never gh): the orgs and groups this host's enrollments sit in —
        # `d3mlabs`, `d3mlabs:ai-flow` — so typing an org narrows to its
        # groups. The repo positional is not completed: it is any of the
        # org's.
        sig { override.params(words: T::Array[String]).returns(T::Array[String]) }
        def completions(words)
          return [] if words.any? { |word| word.include?(Dev::RunnerFamily::Id::SEPARATOR) }

          # Only the runner user's home is read of it; it speaks for nothing.
          runner_user = @runner_user_factory.call(Dev::NoUi.new(out: $stderr))
          discovery = runner_user ? @discovery.also_under(runner_user.home) : @discovery
          discovery.ids.values.select(&:org_scoped?).flat_map { |id| [id.scope_prefix, id.group_prefix] }.compact.uniq.map(&:to_s)
        end

        # Name the repo, locate the group (probing the login at its org
        # first), then the one write.
        #
        # @raise [GroupFlagRetiredError] `--group <name>`
        # @raise [NotAGroupIdError] a positional id that is not a group's
        # @raise [UnnamedRepoError] no repo named and no checkout
        # @raise [RoleAndGroupError] `--role` and a group id together
        # @raise [UnnamedRoleError] no role or group named and none to default to
        # @raise [UngroupedRoleError] the role sits in no group
        # @raise [UserAccountError] the group's org is a user account
        # @raise [RepoNotInOrgError] the repo is not the group's org's
        # @raise [PoolNotRegisteredError] the role's group does not exist at the org
        # @raise [Dev::RunnerGroups::NoSuchGroupError] the named group does not exist at the org
        # @raise [Dev::EnrolledRunner::MalformedRepoError] a repo that is not owner/repo
        # @raise [Dev::OperatorAccess::RefusedError] the login cannot read the org's groups
        # @raise [Dev::RunnerGroups::UnpinnedGroupError] a public repo into an unpinned group
        # @raise [Dev::RunnerGroups::Error] `--revoke` from a group open to every repo
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          retired = args.value(GROUP_FLAG)
          if retired
            raise GroupFlagRetiredError,
              "#{GROUP_FLAG} #{retired} is retired — the group is its id, `<org>:<group>`, in the positionals: " \
                "dev runner grant <owner/repo> <org>:#{retired} (the id is the frame's title in `dev runner status`, before the role)"
          end

          named = named_positionals(args)
          repo = named_repo(named.repo, context)
          pool = locate_pool(args, context, repo, named.group_id)
          if args.flag?(REVOKE_FLAG)
            @groups.exclude!(pool.group, repo, org: pool.org, ui: context.ui)
          else
            @groups.admit!(pool.group, repo, org: pool.org, ui: context.ui)
          end
        end

        private

        # The positionals told apart by shape: a repo holds `/` and no
        # `:`; a group id holds `:` (a repo-scoped id — `owner/repo:role`
        # — holds both and is refused: grant takes a group). Each at most
        # once, in either order.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Named]
        # @raise [NotAGroupIdError] an id that is not `<org>:<group>`
        # @raise [ArgumentError] a third positional, or two of one kind
        sig { params(args: Cli::ParsedArgs).returns(Named) }
        def named_positionals(args)
          ids, repos = args.positionals.partition { |word| word.include?(Dev::RunnerFamily::Id::SEPARATOR) }
          if repos.length > 1 || ids.length > 1
            raise ArgumentError,
              "grant takes one repository and one group id — got #{args.positionals.join(", ")}; a role goes in #{ROLE_FLAG}"
          end

          group_id = ids.first && Dev::RunnerFamily::Id.parse(T.must(ids.first))
          if group_id && !group_id.group_prefix?
            raise NotAGroupIdError,
              "#{group_id} names a #{group_id.kind} — grant takes a group, `<org>:<group>`" \
                "#{" (#{group_id.group_prefix})" if group_id.group_prefix}"
          end

          Named.new(repo: repos.first, group_id: group_id)
        end

        # The group the grant writes, by whichever way addressed it: a
        # role's (`--role`, or the checkout's one reference) or the one
        # the group id names.
        #
        # @param args [Cli::ParsedArgs]
        # @param context [ExecutionContext]
        # @param repo [String] "owner/repo"
        # @param group_id [Dev::RunnerFamily::Id, nil] `<org>:<group>`, when given
        # @return [Pool]
        # @raise [RoleAndGroupError] both given
        sig { params(args: Cli::ParsedArgs, context: ExecutionContext, repo: String, group_id: T.nilable(Dev::RunnerFamily::Id)).returns(Pool) }
        def locate_pool(args, context, repo, group_id)
          role = args.value(ROLE_FLAG)
          if group_id && role
            raise RoleAndGroupError,
              "#{ROLE_FLAG} #{role} and #{group_id} both name the group — one group, two spellings; pass one " \
                "(#{ROLE_FLAG} for a declared role's pool, <org>:<group> for a group made in the org's settings)"
          end

          group_id ? named_pool(group_id, repo, context) : role_pool(args, context)
        end

        # A runner group named by its id — a human's pool, which no
        # declaration addresses. It must exist: a named contract has
        # nothing for RunnerGroups to converge, so `converge!` is its
        # lookup, refusing a group the org lacks and naming where a human
        # makes one. The repo must be the org's: an org's group selects
        # the org's own repositories alone.
        #
        # @param group_id [Dev::RunnerFamily::Id] `<org>:<group>`
        # @param repo [String] "owner/repo"
        # @param context [ExecutionContext]
        # @return [Pool]
        # @raise [RepoNotInOrgError] the repo is another owner's
        # @raise [UserAccountError] the org is a user account
        # @raise [Dev::OperatorAccess::RefusedError]
        # @raise [Dev::RunnerGroups::NoSuchGroupError]
        sig { params(group_id: Dev::RunnerFamily::Id, repo: String, context: ExecutionContext).returns(Pool) }
        def named_pool(group_id, repo, context)
          org = group_id.org
          name = T.must(group_id.group)
          unless T.must(repo.split("/").first).casecmp?(org)
            raise RepoNotInOrgError,
              "#{repo} is not #{org}'s — an org's runner group selects the org's own repositories alone, so #{group_id} cannot admit it"
          end
          if @registry.repository(repo).user_owned?
            raise UserAccountError,
              "#{org} is a user account: it has no runner groups, so there is no '#{name}' for #{repo} to be granted " \
                "(#{RunnerRole::SCOPE_DOC_URL})"
          end

          @operator_access.check_group_access!(org: org, ui: context.ui)
          group = @groups.converge!(RunnerGroupContract.new(name: name), org: org, ui: context.ui)
          Pool.new(org: org, group: group)
        end

        # A declared role's group at its declaring project's org: the role
        # `--role` names, else the one the checkout references. The pool is
        # register's to make and to converge; a missing one is refused
        # naming that, a drifted one is said with the same remedy, and the
        # public-repo rule then holds against the group as it is.
        #
        # @param args [Cli::ParsedArgs]
        # @param context [ExecutionContext]
        # @return [Pool]
        # @raise [UnnamedRoleError]
        # @raise [UngroupedRoleError] the role sits in no group
        # @raise [UserAccountError] the declaring project is a user account's
        # @raise [Dev::OperatorAccess::RefusedError]
        # @raise [PoolNotRegisteredError] the group does not exist at the org
        sig { params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Pool) }
        def role_pool(args, context)
          selection = select_role(args, context)
          role = selection.role
          # Grant reads roles from their projects' dev.yml (RoleResolver),
          # whose addresses are the repo form.
          address = T.cast(T.must(selection.address), RunnerRole::Address::AtRepo)
          contract = role.group
          if contract.nil?
            raise UngroupedRoleError,
              "runner role '#{role.name}' (#{address}) sits in no runner group — its slots are #{address.repo}'s own, " \
                "and a repo's runners take jobs from that repo alone; there is no access to grant"
          end

          org = T.must(address.repo.split("/").first)
          if @registry.repository(address.repo).user_owned?
            raise UserAccountError,
              "#{org} is a user account: it has no runner groups to hold '#{contract.name}', so the #{role.name} role has " \
                "no pool to grant access to (#{RunnerRole::SCOPE_DOC_URL})"
          end

          @operator_access.check_group_access!(org: org, ui: context.ui)
          group = @registry.group(org: org, name: contract.name)
          if group.nil?
            raise PoolNotRegisteredError,
              "#{org} has no runner group '#{contract.name}' — the #{role.name} pool is not made yet. The group is its owner's " \
                "to make, pinned from the fleet's pools file (plans#105); `dev runner register #{ROLE_FLAG} #{address}` on a " \
                "host then admits #{address.repo}, and grant the rest"
          end

          # What the group pins is its owner's (the fleet's pools file),
          # not the role's: a role's contract names the group and nothing
          # of its pins, so there is no drift to say here — the access is
          # written as the group stands, under admit!'s public-repo rule.
          Pool.new(org: org, group: group)
        end

        # The repository the grant is for: the positional, else the
        # enclosing checkout's — checked for shape before gh is asked
        # anything about it.
        #
        # @param named [String, nil] the repo positional, when given
        # @param context [ExecutionContext]
        # @return [String] "owner/repo"
        # @raise [UnnamedRepoError] no positional and no checkout
        # @raise [Dev::EnrolledRunner::MalformedRepoError] not an owner/repo
        sig { params(named: T.nilable(String), context: ExecutionContext).returns(String) }
        def named_repo(named, context)
          repo = named
          if repo.nil?
            if context.project.nil?
              raise UnnamedRepoError,
                "the repository derives from the enclosing checkout — run inside one, or name it: dev runner grant <owner/repo>"
            end
            repo = @repo_resolver.call
          end
          # The one owner/repo check dev has; the enrolled runner it derives
          # is not wanted, the refusal is.
          Dev::EnrolledRunner.for(repo)
          repo
        end

        # The role whose group is written: `--role`, else the one role the
        # checkout references — resolved as its declaring project's own,
        # whichever way it is spelled.
        #
        # @param args [Cli::ParsedArgs]
        # @param context [ExecutionContext]
        # @return [RoleResolver::Resolution]
        # @raise [UnnamedRoleError]
        sig { params(args: Cli::ParsedArgs, context: ExecutionContext).returns(RoleResolver::Resolution) }
        def select_role(args, context)
          text = args.value(ROLE_FLAG) || referenced_role(context)
          @role_resolver.declaring(text, project: context.project, checkout_repo: -> { @repo_resolver.call })
        end

        # The one role the checkout references (`from:`), by name — the
        # default when neither flag addresses a group.
        #
        # @param context [ExecutionContext]
        # @return [String]
        # @raise [UnnamedRoleError] no checkout, no reference, or several
        sig { params(context: ExecutionContext).returns(String) }
        def referenced_role(context)
          project = context.project
          if project.nil?
            raise UnnamedRoleError,
              "outside a checkout the group is named: #{ROLE_FLAG} owner/repo:<name> (#{ROLE_FLAG} #{RunnerRole::Address::EXAMPLE}) " \
                "for a declared role's pool, or its id, <org>:<group>, for a group made in the org's settings"
          end

          references = project.runner_roles.values.grep(RunnerRole::Reference)
          case references.length
          when 1
            T.must(references.first).name
          when 0
            raise UnnamedRoleError,
              "this checkout's dev.yml references no role (runner_roles: { <name>: { from: owner/repo } }), so none is " \
                "implied — pass #{ROLE_FLAG} owner/repo:<name>, #{ROLE_FLAG} <name> for a role this dev.yml declares, " \
                "or its id, <org>:<group>, for a group made in the org's settings"
          else
            addresses = references.map { |reference| reference.address.to_s }.join(", ")
            raise UnnamedRoleError,
              "this checkout references #{references.length} roles (#{addresses}) — pass #{ROLE_FLAG} naming one"
          end
        end
      end
    end
  end
end

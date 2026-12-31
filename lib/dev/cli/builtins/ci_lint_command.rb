# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/cli/github_role_declarations"
require "dev/fleet/inventory_reader"
require "dev/fleet/runs_on_lint"
require "dev/fleet/workflow_demands"
require "dev/github_remote"
require "dev/lifecycle/gh"
require "dev/lifecycle/git"

module Dev
  module Cli
    module Builtins
      # `dev ci lint`: hold this repo's workflows' `runs-on` against the
      # pools of its owner's fleet (Dev::Fleet::RunsOnLint, dev#1085). The
      # repo is the checkout's `origin`; the fleet is `<owner>/fleet`'s
      # latest deploy record, read through gh as the current login. One
      # line per demand under a frame naming the fleet and its generation;
      # a demand nothing serves ends the verb non-zero naming the fleet
      # and the pool to ask for. A repo in no fleet is one notice and a
      # clean exit — there is nothing to hold the workflows against.
      class CiLintCommand < BuiltinCommand
        extend T::Sig

        # `lint` takes no positional.
        class UnexpectedArgumentError < ArgumentError; end

        # The checkout has no GitHub `origin` to name the repo by.
        class NoOriginError < RuntimeError; end

        # Builds the lint over a checkout; injected so a test hands one over a fake forge.
        LintFactory = T.type_alias { T.proc.params(root: Pathname).returns(Dev::Fleet::RunsOnLint) }
        # Builds the git over a checkout the repo is read from.
        GitFactory = T.type_alias { T.proc.params(root: Pathname).returns(Lifecycle::Git) }

        NOTICE_GLYPH = "{{?}}"
        NOTHING_ASKED = "no workflow asks for a self-hosted runner"

        # The lint over a checkout as the shell composes it: the workflows
        # under the root, a reusable workflow's roles and the fleet's
        # deploy record both through gh as the current login.
        DEFAULT_LINT_FACTORY = T.let(
          lambda { |root|
            Dev::Fleet::RunsOnLint.new(
              demands: Dev::Fleet::WorkflowDemands.new(root:, roles: GithubRoleDeclarations.new),
              inventories: Dev::Fleet::InventoryReader.new(gh: Lifecycle::Gh.new(root:)),
            )
          },
          LintFactory,
        )
        DEFAULT_GIT_FACTORY = T.let(->(root) { Lifecycle::Git.new(root:) }, GitFactory)

        # @param lint_factory [Proc] the lint over a checkout
        # @param git_factory [Proc] the git over a checkout
        sig { params(lint_factory: LintFactory, git_factory: GitFactory).void }
        def initialize(lint_factory: DEFAULT_LINT_FACTORY, git_factory: DEFAULT_GIT_FACTORY)
          super()
          @lint_factory = lint_factory
          @git_factory = git_factory
        end

        sig { override.returns(String) }
        def desc
          "Check the workflows' runs-on against the pools of this repo's fleet"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        # The lint reads workflows and the forge, never the lock.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        # @raise [UnexpectedArgumentError]
        # @raise [NoOriginError]
        # @raise [Dev::Fleet::RunsOnLint::UnservedDemandError] a demand nothing serves
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          raise UnexpectedArgumentError, "ci lint takes no argument: got #{args.positionals.map(&:inspect).join(", ")}" unless args.positionals.empty?

          root = context.project!.root
          repo = repo_of(root)
          report = @lint_factory.call(root).check(repo:)
          ui = context.ui
          notice = report.notice
          if notice
            ui.note("#{NOTICE_GLYPH} #{notice}")
            return
          end

          ui.frame("runs-on of #{repo} against #{report.inventory}") do
            ui.note("#{Dev::Fleet::RunsOnLint::SERVED_GLYPH} #{NOTHING_ASKED}") if report.verdicts.empty?
            report.verdicts.each { |verdict| ui.note(verdict.line) }
          end
          report.assert_served!
        end

        private

        # @param root [Pathname] the checkout
        # @return [String] "owner/repo" as `origin` names it
        # @raise [NoOriginError]
        sig { params(root: Pathname).returns(String) }
        def repo_of(root)
          GithubRemote.owner_repo(@git_factory.call(root).capture(["remote", "get-url", "origin"]))
        rescue Lifecycle::Git::CommandFailedError, GithubRemote::NotGithubError => e
          raise NoOriginError, "the repo whose fleet is read is named by the checkout's `origin` remote, and #{root} has no GitHub origin to read: #{e.message}"
        end
      end
    end
  end
end

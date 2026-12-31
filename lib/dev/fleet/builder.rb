# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/github_remote"
require "dev/lifecycle/builder"
require "dev/lifecycle/builder_spec"
require "dev/lifecycle/carried_workflow"
require "dev/lifecycle/git"
require "dev/lifecycle/project_version"
require "dev/lifecycle/target"
require_relative "deploy_workflow"
require_relative "plan"
require_relative "planner"
require_relative "pools_parser"

module Dev
  module Fleet
    # The `fleet` built-in builder (`builder: fleet`, or `builder: { fleet:
    # { pools: <path> } }`): the stage is one file, `plan.yml`, the Plan
    # the pools file and the lock derive to (Planner). A fleet repo is a
    # pools file, a `dependencies.rb` pinning each roles archive its pools
    # name, a `VERSION`, and this target; `dev release` ships the plan
    # and `dev runner apply` on a host reads it back.
    #
    # The generation is the fleet's VERSION, so a fleet without one has
    # no plan to build: a generation is a release of the fleet, and a host
    # records which one put a slot there — named by the fleet repo, read
    # from the checkout's `origin` remote (GithubRemote), which is the
    # one fact about itself the fleet does not declare.
    #
    # `build-id.json` records the builder as `fleet`, at the plan schema
    # it writes.
    #
    # The project root, the pools file's path, the parser, the planner
    # and the checkout's git are fixed for a checkout and so are
    # constructor-owned; the target is per call.
    class Builder
      extend T::Sig
      include Lifecycle::Builder

      # The pools file the target names is not in the checkout.
      class PoolsFileMissingError < RuntimeError; end

      # The fleet keeps no VERSION: no generation to write.
      class NoVersionError < RuntimeError; end

      # The checkout has no `origin` remote, or one that is not a GitHub
      # repo's: no fleet to name the generation by.
      class NoOriginError < RuntimeError; end

      # What the manifest records for a stage this builder makes: the
      # name dev.yml declares it by.
      NAME = Lifecycle::BuilderSpec::Fleet::NAME

      # The target option naming the pools file.
      POOLS_OPTION = Lifecycle::BuilderSpec::Fleet::POOLS_KEY

      # @param project_root [Pathname] the fleet checkout
      # @param pools [Pathname] the pools file, relative to the project root
      # @param planner [Planner] what derives the plan
      # @param parser [PoolsParser] the pools file grammar
      # @param git [Lifecycle::Git] the checkout's git, where `origin` names the fleet repo
      sig { params(project_root: Pathname, pools: Pathname, planner: Planner, parser: PoolsParser, git: Lifecycle::Git).void }
      def initialize(project_root:, pools:, planner:, parser: PoolsParser.new, git: Lifecycle::Git.new(root: project_root))
        @project_root = project_root
        @pools = pools
        @planner = planner
        @parser = parser
        @git = git
      end

      # @param target [Lifecycle::Target] unused: the plan is the fleet's, one per checkout
      # @param stage [Pathname] the fresh stage; gets `plan.yml`
      # @return [void]
      # @raise [PoolsFileMissingError]
      # @raise [NoVersionError]
      # @raise [NoOriginError]
      # @raise [PoolsParser::MalformedPoolsFileError, PoolsParser::AnotherOwnersScopeError] and the Pool, PoolsFile and Host refusals
      # @raise [Planner::RoleUnreadableError, Planner::UnpinnedWorkflowProjectError, Planner::WorkflowProjectNoSeriesError,
      #   Planner::PublicRepoInUnpinnedGroupError]
      sig { override.params(target: Lifecycle::Target, stage: Pathname).void }
      def fill(target, stage)
        _ = target
        fleet = fleet_repo
        plan = @planner.plan(pools_file(owner: T.must(fleet.split("/").first)), fleet: fleet, version: generation_version)
        (stage / Plan::FILE_NAME).write(plan.render)
      end

      # The fleet workflow the deploy dispatches (DeployWorkflow) must be
      # in the fleet repo, current: a missing copy, or a marked one behind
      # this dev's render, is not the build's to refuse — the plan is whole
      # without it — but the deploy of this very plan lands nowhere, or on
      # a body that has moved, so the build says so and names `dev fleet
      # init`. An unmarked copy is the repo's: nothing to warn of.
      #
      # @param target [Lifecycle::Target] unused: the workflow is the fleet's, one per checkout
      # @return [Array<String>] the one warning, or none
      sig { override.params(target: Lifecycle::Target).returns(T::Array[String]) }
      def advisories(target)
        _ = target
        workflow = DeployWorkflow.new(root: @project_root)
        copy = workflow.carried.state
        case copy
        when Lifecycle::CarriedWorkflow::State::Missing
          ["#{workflow.path} is not in the checkout — `dev deploy runners` dispatches it on every host; run `dev fleet init` and commit it"]
        when Lifecycle::CarriedWorkflow::State::Marked
          if copy.current?
            []
          else
            ["#{workflow.path} is behind the workflow this dev ships — run `dev fleet init` and commit the update"]
          end
        when Lifecycle::CarriedWorkflow::State::Unmarked
          []
        else
          # simplecov:disable — the module is sealed with no other member; T.absurd keeps the static proof.
          T.absurd(copy)
          # simplecov:enable
        end
      end

      # The one option the builder takes: the pools file's path.
      sig { override.returns(T::Array[String]) }
      def target_options_schema
        [POOLS_OPTION]
      end

      sig { override.returns(String) }
      def name
        NAME
      end

      # The schema of the plan written: what a host's dev must read.
      sig { override.returns(T.nilable(String)) }
      def version
        Plan::SCHEMA.to_s
      end

      private

      # @param owner [String] the fleet repo's owner, whose families alone the file may place
      # @return [PoolsFile]
      # @raise [PoolsFileMissingError]
      sig { params(owner: String).returns(PoolsFile) }
      def pools_file(owner:)
        path = @project_root / @pools
        unless path.file?
          raise PoolsFileMissingError,
            "the fleet's pools file is not at #{path} — the `#{NAME}` builder reads `#{@pools}` (`builder: { #{NAME}: " \
              "{ #{POOLS_OPTION}: <path> } }` names another)"
        end

        @parser.parse(path.read, owner: owner)
      end

      # @return [String] the fleet's VERSION
      # @raise [NoVersionError]
      sig { returns(String) }
      def generation_version
        declared = Lifecycle::ProjectVersion.declared(@project_root)
        return declared if declared

        raise NoVersionError,
          "the fleet keeps no #{Lifecycle::ProjectVersion::FILE_NAME} — a plan's generation is the fleet's version, which " \
            "`dev release` bumps; declare one"
      end

      # @return [String] the fleet repo, "owner/repo", as the checkout's `origin` names it
      # @raise [NoOriginError]
      sig { returns(String) }
      def fleet_repo
        GithubRemote.owner_repo(@git.capture(["remote", "get-url", "origin"]))
      rescue Lifecycle::Git::CommandFailedError, GithubRemote::NotGithubError => e
        raise NoOriginError,
          "the fleet's generation is named by its repo, read from the checkout's `origin` remote, and #{@project_root} has no " \
            "GitHub origin to read: #{e.message}"
      end
    end
  end
end

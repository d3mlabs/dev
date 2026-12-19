# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/builder"
require "dev/lifecycle/builder_spec"
require "dev/lifecycle/project_version"
require "dev/lifecycle/target"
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
    # records which one put a slot there.
    #
    # `build-id.json` records the builder as `fleet`, at the plan schema
    # it writes.
    #
    # The project root, the pools file's path, the parser and the planner
    # are fixed for a checkout and so are constructor-owned; the target is
    # per call.
    class Builder
      extend T::Sig
      include Lifecycle::Builder

      # The pools file the target names is not in the checkout.
      class PoolsFileMissingError < RuntimeError; end

      # The fleet keeps no VERSION: no generation to write.
      class NoVersionError < RuntimeError; end

      # What the manifest records for a stage this builder makes: the
      # name dev.yml declares it by.
      NAME = Lifecycle::BuilderSpec::Fleet::NAME

      # The target option naming the pools file.
      POOLS_OPTION = Lifecycle::BuilderSpec::Fleet::POOLS_KEY

      # @param project_root [Pathname] the fleet checkout
      # @param pools [Pathname] the pools file, relative to the project root
      # @param planner [Planner] what derives the plan
      # @param parser [PoolsParser] the pools file grammar
      sig { params(project_root: Pathname, pools: Pathname, planner: Planner, parser: PoolsParser).void }
      def initialize(project_root:, pools:, planner:, parser: PoolsParser.new)
        @project_root = project_root
        @pools = pools
        @planner = planner
        @parser = parser
      end

      # @param target [Lifecycle::Target] unused: the plan is the fleet's, one per checkout
      # @param stage [Pathname] the fresh stage; gets `plan.yml`
      # @return [void]
      # @raise [PoolsFileMissingError]
      # @raise [NoVersionError]
      # @raise [PoolsParser::MalformedPoolsFileError] and the Pool, PoolsFile and Host refusals
      # @raise [Planner::RoleUnreadableError, Planner::RolePlacementError, Planner::PublicRepoInUnpinnedGroupError]
      sig { override.params(target: Lifecycle::Target, stage: Pathname).void }
      def fill(target, stage)
        _ = target
        plan = @planner.plan(pools_file, version: generation_version)
        (stage / Plan::FILE_NAME).write(plan.render)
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

      # @return [PoolsFile]
      # @raise [PoolsFileMissingError]
      sig { returns(PoolsFile) }
      def pools_file
        path = @project_root / @pools
        unless path.file?
          raise PoolsFileMissingError,
            "the fleet's pools file is not at #{path} — the `#{NAME}` builder reads `#{@pools}` (`builder: { #{NAME}: " \
              "{ #{POOLS_OPTION}: <path> } }` names another)"
        end

        @parser.parse(path.read)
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
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "dev/runner_role"
require "dev/value_equality"
require_relative "pinned_project"

module Dev
  module Fleet
    # One workflow a group admits, as the pools file's `workflows:` under
    # the group key spells it: `<project>: <path>` — the project one the
    # fleet's lock pins (or `dev`), the path a reusable workflow under
    # its `.github/workflows/`. The group's pins are the group owner's:
    # which callers may run on the group's runners is decided where the
    # fleet is declared, not in each role's declaration (plans#105).
    #
    # The ref is not spelled: it is derived at build from the project's
    # pinned version (#pin), so the plan pins `@refs/tags/v1` when the
    # lock pins ai-flow at 1.x, and moves when the lock moves.
    class AdmittedWorkflow
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A path that is not under the project's workflows directory: a
      # reusable workflow lives nowhere else.
      class PathOutsideWorkflowsError < ArgumentError; end

      # @return [String] the pin's name the entry names (`ai-flow`, `dev`)
      sig { returns(String) }
      attr_reader :project

      # @return [String] the workflow's path in the project (`.github/workflows/ai-commands.yml`)
      sig { returns(String) }
      attr_reader :path

      # @param project [String]
      # @param path [String]
      # @raise [PathOutsideWorkflowsError]
      sig { params(project: String, path: String).void }
      def initialize(project:, path:)
        unless path.start_with?(RunnerRole::WORKFLOWS_DIR) && path.length > RunnerRole::WORKFLOWS_DIR.length
          raise PathOutsideWorkflowsError,
            "`#{project}: #{path}` names no reusable workflow — a workflow's path is under #{RunnerRole::WORKFLOWS_DIR} " \
              "(`#{project}: #{RunnerRole::WORKFLOWS_DIR}<file>.yml`)"
        end

        @project = project
        @path = path
        freeze
      end

      # The pin GitHub's group takes, at the series of the project's
      # pinned version: `<owner/repo>/<path>@refs/tags/v<major>`.
      #
      # @param pinned [PinnedProject] the project as the fleet pins it; must be this entry's project
      # @return [String]
      # @raise [PinnedProject::NoSeriesError]
      sig { params(pinned: PinnedProject).returns(String) }
      def pin(pinned)
        "#{pinned.repo}/#{@path}@refs/tags/#{pinned.series}"
      end

      # The entry as the pools file spells it: `<project>: <path>`.
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        "#{@project}: #{@path}"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@project, @path]
      end
    end
  end
end

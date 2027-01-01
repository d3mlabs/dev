# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../version"
require_relative "carried_workflow"

module Dev
  module Lifecycle
    # A workflow dev ships under `share/workflows/` as a project carries it
    # at `.github/workflows/<name>`: dev's template, the project's copy, and
    # the copy's state read through CarriedWorkflow with dev as the package
    # and the running dev's version. A verb that needs the copy and finds
    # it missing refuses naming the `cp`; one that finds a marked copy that
    # is not this dev's render refuses naming the version the marker
    # carries against the running dev's. An unmarked copy is the repo's
    # own and never refused. Which verb renders a copy is the caller's:
    # the plan and fleet stubs by their `init` (Plan::DispatchWorkflow,
    # Fleet::DeployWorkflow), the lifecycle stubs by the `cp`.
    class ShippedWorkflow
      extend T::Sig

      # The project carries no copy of the workflow.
      class WorkflowMissingError < RuntimeError; end

      # The project's copy carries dev's marker and is not this dev's
      # render: another version's, or edited under the marker.
      class WorkflowStaleError < RuntimeError; end

      # dev's own copies, relative to this file (lib/dev/lifecycle/ → the
      # repo or libexec root), the installed location under brew.
      SHARE_DIR = T.let(
        Pathname(File.expand_path(File.join(T.must(__dir__), "..", "..", "..", "share", "workflows"))),
        Pathname,
      )
      # Where a project carries its copies, relative to its root.
      PROJECT_DIR = T.let(Pathname(".github/workflows"), Pathname)
      # The package every shipped workflow's marker names.
      PACKAGE = "dev"

      sig { returns(String) }
      attr_reader :file_name

      # @param file_name [String] the workflow's file name, the same on both sides
      # @param root [Pathname] the project root
      # @param version [String] the running dev's version, what a render is at and a marked copy is read against
      sig { params(file_name: String, root: Pathname, version: String).void }
      def initialize(file_name:, root:, version: Dev::Version.current)
        @file_name = file_name
        @root = root
        @version = version
      end

      # @return [Pathname] dev's own copy: the template, without the marker line
      sig { returns(Pathname) }
      def source
        SHARE_DIR / @file_name
      end

      # @return [Pathname] the project's copy, relative to its root
      sig { returns(Pathname) }
      def project_path
        PROJECT_DIR / @file_name
      end

      # @return [Pathname] the project's copy
      sig { returns(Pathname) }
      def path
        @root / project_path
      end

      # @return [Boolean] whether the project carries the copy
      sig { returns(T::Boolean) }
      def installed?
        path.file?
      end

      # The project's copy as a carried workflow: dev's template at the
      # running dev's version, owned by whoever holds the marker.
      #
      # @return [CarriedWorkflow]
      sig { returns(CarriedWorkflow) }
      def carried
        CarriedWorkflow.new(path:, template: source.read, package: PACKAGE, version: @version)
      end

      # The shell line that puts a copy in place, as the missing refusal
      # names it. What it copies is the template, unmarked: the repo's own
      # from then on.
      #
      # @return [String]
      sig { returns(String) }
      def copy_instruction
        "mkdir -p #{PROJECT_DIR} && cp #{source} #{project_path}"
      end

      # Refuse before a verb dispatches the copy when the project carries
      # none, or a marked one that is not this dev's render. An unmarked
      # copy is the repo's: dispatched as it is.
      #
      # @param purpose [String] what the verb does with the copy, for the missing refusal
      # @return [void]
      # @raise [WorkflowMissingError]
      # @raise [WorkflowStaleError]
      sig { params(purpose: String).void }
      def assert_current!(purpose:)
        copy = carried.state
        case copy
        when CarriedWorkflow::State::Missing
          raise WorkflowMissingError,
            "#{@root} has no #{project_path}: #{purpose} — copy it in and commit it (#{copy_instruction})"
        when CarriedWorkflow::State::Unmarked
          nil
        when CarriedWorkflow::State::Marked
          return if copy.current?

          raise WorkflowStaleError,
            "#{@root}'s #{project_path} #{stale_reason(copy)} — run `#{copy.refresh}` and commit the update, " \
              "or drop the marker to own the copy"
        else
          # simplecov:disable — the module is sealed with no other member; T.absurd keeps the static proof.
          T.absurd(copy)
          # simplecov:enable
        end
      end

      private

      # Why a marked copy is not this dev's render, the version it found
      # against the running dev's.
      #
      # @param copy [CarriedWorkflow::State::Marked]
      # @return [String]
      sig { params(copy: CarriedWorkflow::State::Marked).returns(String) }
      def stale_reason(copy)
        found = copy.version
        if copy.package != PACKAGE
          "is #{copy.package}'s render, not dev's"
        elsif found.nil?
          "carries dev's marker from before it named a version (this dev is #{@version})"
        elsif found == @version
          "is marked as dev #{@version}'s render, this dev's, but differs from it"
        else
          "was rendered from dev #{found} and this dev is #{@version}"
        end
      end
    end
  end
end

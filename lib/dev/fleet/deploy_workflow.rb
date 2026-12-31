# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../lifecycle/shipped_workflow"
require_relative "../plan/mirror"
require_relative "host_name"

module Dev
  module Fleet
    # The contract of the fleet workflow dev ships
    # (`share/workflows/dev-fleet.yml`, the stub whose one job calls the
    # body at dev's series tag): the file name a fleet repo carries it
    # under, the marker that makes the repo's copy dev's to update, the
    # inputs a deploy's dispatch sends, the name the run takes from them
    # (so the publisher finds it — `workflow_dispatch` answers no id) and
    # the step whose lines are the host's own frame — spelled once here.
    # `dev fleet init` mirrors the stub into the fleet repo; a copy
    # carrying the marker is refreshed on the next `init`, and `dev build
    # fleet` warns of a copy that is behind.
    class DeployWorkflow
      extend T::Sig

      FILE_NAME = "dev-fleet.yml"
      # The body the stub's one job `uses:` at dev's series tag, in dev's
      # own `.github/workflows/` under the stub's own name: dev is no fleet
      # repo, so nothing in dev's checkout dispatches the stub by that name.
      BODY_PATH = T.let("d3mlabs/dev/.github/workflows/#{FILE_NAME}".freeze, String)

      # Ownership marker, the first line of the shipped file: present = a
      # dev-managed mirror `init` may overwrite; absent = repo-owned.
      MARKER = "# mirrored from dev share/workflows/dev-fleet.yml — do not hand-edit; run `dev fleet init` to update"

      # The `workflow_dispatch` inputs, in the stub's order.
      HOST_INPUT = "host"
      GENERATION_INPUT = "generation"
      VERB_INPUT = "verb"
      ASSET_INPUT = "asset"
      ID_INPUT = "id"
      INPUTS = T.let([HOST_INPUT, GENERATION_INPUT, VERB_INPUT, ASSET_INPUT, ID_INPUT].freeze, T::Array[String])

      # The two verbs the job runs on the host, as `verb` spells them.
      PLAN_VERB = "plan"
      APPLY_VERB = "apply"
      VERBS = T.let([PLAN_VERB, APPLY_VERB].freeze, T::Array[String])

      # The body's step that runs the verb: its log lines are the host's
      # frame, which the publisher echoes for a `--dry-run`.
      VERB_STEP = "dev runner"

      class << self
        extend T::Sig

        # The name the stub gives the run from the inputs, and the one the
        # publisher looks for: `fleet <verb> <host> <generation> <id>`.
        #
        # @param host [HostName]
        # @param generation [String] the plan's version
        # @param verb [String] PLAN_VERB or APPLY_VERB
        # @param id [String] the dispatch id minted for this run
        # @return [String]
        sig { params(host: HostName, generation: String, verb: String, id: String).returns(String) }
        def run_name(host:, generation:, verb:, id:)
          "fleet #{verb} #{host} #{generation} #{id}"
        end
      end

      # @param root [Pathname] the project root
      sig { params(root: Pathname).void }
      def initialize(root:)
        @shipped = T.let(Lifecycle::ShippedWorkflow.new(file_name: FILE_NAME, root:), Lifecycle::ShippedWorkflow)
      end

      # @return [Pathname] the project's copy
      sig { returns(Pathname) }
      def path
        @shipped.path
      end

      # @return [Pathname] dev's own copy
      sig { returns(Pathname) }
      def source
        @shipped.source
      end

      # The project's copy as `dev fleet init` manages it: dev's file,
      # verbatim, owned by whoever holds the marker.
      #
      # @return [Dev::Plan::Mirror]
      sig { returns(Dev::Plan::Mirror) }
      def mirror
        Dev::Plan::Mirror.new(path:, rendered: source.read, marker: MARKER)
      end
    end
  end
end

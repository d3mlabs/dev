# typed: strict
# frozen_string_literal: true

require "securerandom"
require "sorbet-runtime"
require_relative "dispatch_workflow"
require_relative "issue_ref"

module Dev
  module Plan
    # One dispatch of the plan workflow (`share/workflows/dev-plan.yml`): a
    # node's build, or — with no node — a sub-plan's own driver. What the
    # driver sends as `workflow_dispatch` inputs, and what the stub derives
    # from them: the run's name, by which the driver finds the run
    # `workflow_dispatch` returns no id for, and the concurrency group
    # GitHub serialises it under. Both schemes are spelled here and in the
    # stub's expressions; the stub test holds them together.
    class Dispatch < T::Struct
      extend T::Sig

      # What two refs joined into one input are separated by.
      BASES_SEPARATOR = ","
      # The id's instant, as dev's build ids spell one.
      ID_INSTANT_FORMAT = "%Y%m%dT%H%M%SZ"
      # What keeps two ids minted in one second apart.
      ID_NONCE_BYTES = 2
      # The two run names, read back: a node's pass names the plan, the
      # node and the id; a driver's the plan and the id.
      NODE_RUN_NAME = /\Aplan build-node (?<plan>\S+) (?<node>\S+) (?<id>\S+)\z/
      DRIVER_RUN_NAME = /\Aplan build (?<plan>\S+) (?<id>\S+)\z/

      class << self
        extend T::Sig

        # The issue a run is for, read off the name the stub gave it: the
        # node of a `plan build-node …` run, the plan of a `plan build …`
        # one — how a reader of the workflow's listing finds a node's run
        # when `workflow_dispatch` returned no id.
        #
        # @param run_name [String] the run's display title
        # @return [IssueRef, nil] nil for a run of another shape, or one
        #   whose ref is not the `owner/repo#n` the inputs carry
        sig { params(run_name: String).returns(T.nilable(IssueRef)) }
        def subject_of(run_name)
          match = NODE_RUN_NAME.match(run_name)
          ref = match ? match[:node] : DRIVER_RUN_NAME.match(run_name)&.[](:plan)
          return nil unless ref&.match?(IssueRef::QUALIFIED)

          IssueRef.parse(ref, default_repo: "")
        end

        # A fresh dispatch id: `<utc instant>-<nonce>`, what the stub names
        # the run from, and what a `--local` pass mints for itself since no
        # driver did.
        #
        # @param now [Time] (injectable for tests)
        # @param nonce [String] (injectable for tests)
        # @return [String]
        sig { params(now: Time, nonce: String).returns(String) }
        def mint_id(now: Time.now, nonce: SecureRandom.hex(ID_NONCE_BYTES))
          "#{now.utc.strftime(ID_INSTANT_FORMAT)}-#{nonce}"
        end
      end

      # The plan being built.
      const :plan, IssueRef
      # The node to build; nil dispatches the plan's own driver (a sub-plan).
      const :node, T.nilable(IssueRef)
      # The node's base refs — its dependencies' PR heads; empty for a root
      # node or a driver.
      const :bases, T::Array[String], default: []
      # Login of the person who asked for the build.
      const :requester, String
      # The dispatch id the driver minted (`<utc instant>-<nonce>`).
      const :id, String
      # The agent model passed through from `--model`; nil leaves the node's own.
      const :model, T.nilable(String), default: nil
      # The driver's run URL, echoed by the node's start comment; nil for a
      # laptop driver.
      const :driver_run, T.nilable(String), default: nil
      # The runner label the job demands beside `self-hosted`.
      const :runner, String
      # The title of the node (or the sub-plan) dispatched — not an input
      # of the workflow, whose job reads the node's body, but what a
      # surface rendering the pass as it runs names it by (the `--local`
      # terminal's nested frame, dev#1152). nil for a dispatch read back
      # from a run's name.
      const :title, T.nilable(String), default: nil
      # Whether the pass reworks the node's existing PR on its branch
      # (dev#1334) rather than building the node afresh — `build-node
      # --rework`, on this machine or dispatched (dev#1339): the stub's
      # `rework` input.
      const :rework, T::Boolean, default: false

      # @return [Boolean] whether this dispatch runs a node's pass (else a driver)
      sig { returns(T::Boolean) }
      def node?
        !node.nil?
      end

      # The name the stub gives the run (`run-name`), from the same inputs.
      #
      # @return [String] `plan build-node <plan> <node> <id>`, or `plan build <plan> <id>` for a driver
      sig { returns(String) }
      def run_name
        if (built = node)
          "plan build-node #{plan} #{built} #{id}"
        else
          "plan build #{plan} #{id}"
        end
      end

      # The concurrency group the stub declares, from the same inputs: one
      # per node, so two dispatches of one node queue behind each other;
      # one per plan for a driver, shared with a surface's own driver job
      # (ai-flow#255).
      #
      # @return [String] `plan-node-<node>`, or `plan-<plan>` for a driver
      sig { returns(String) }
      def concurrency_group
        if (built = node)
          "plan-node-#{built}"
        else
          "plan-#{plan}"
        end
      end

      # The dispatch's inputs as `gh workflow run -f` takes them: every key
      # the stub declares, an optional one empty when unset — except
      # `rework`, which rides only when set. GitHub refuses a dispatch
      # naming an input the stub does not declare, and an adopter's stub
      # from before the input (dev#1339) declares none: a build dispatch
      # never carries it, so it keeps working against such a stub, and a
      # rework dispatch to one is gh's refusal naming the input — `dev
      # plan init` there refreshes the stub.
      #
      # @return [Hash{String => String}] input name → value
      sig { returns(T::Hash[String, String]) }
      def inputs
        always = {
          DispatchWorkflow::PLAN_INPUT => plan.to_s,
          DispatchWorkflow::NODE_INPUT => node.to_s,
          DispatchWorkflow::BASES_INPUT => bases.join(BASES_SEPARATOR),
          DispatchWorkflow::REQUESTER_INPUT => requester,
          DispatchWorkflow::ID_INPUT => id,
          DispatchWorkflow::MODEL_INPUT => model.to_s,
          DispatchWorkflow::DRIVER_RUN_INPUT => driver_run.to_s,
          DispatchWorkflow::RUNNER_INPUT => runner,
        }
        rework ? always.merge(DispatchWorkflow::REWORK_INPUT => DispatchWorkflow::REWORK_SET) : always
      end
    end
  end
end

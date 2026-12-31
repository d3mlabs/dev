# typed: strict
# frozen_string_literal: true

require "securerandom"
require "sorbet-runtime"
require_relative "dispatch_workflow"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "requester"

module Dev
  module Plan
    # One dispatch of the plan workflow (`share/workflows/dev-plan.yml`): a
    # node's pass — always a leaf's, since one driver drives the whole
    # tree and a sub-plan is derived, never started (plans#139). What the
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
      # The run name, read back: a node's pass names the plan, the node
      # and the id.
      NODE_RUN_NAME = /\Aplan build-node (?<plan>\S+) (?<node>\S+) (?<id>\S+)\z/

      class << self
        extend T::Sig

        # The issue a run is for, read off the name the stub gave it: the
        # node of a `plan build-node …` run — how a reader of the
        # workflow's listing finds a node's run when `workflow_dispatch`
        # returned no id. A run of another shape — a `plan build …` run an
        # earlier stub's node-less dispatch left on the listing — is
        # nobody's.
        #
        # @param run_name [String] the run's display title
        # @return [IssueRef, nil] nil for a run of another shape, or one
        #   whose ref is not the `owner/repo#n` the inputs carry
        sig { params(run_name: String).returns(T.nilable(IssueRef)) }
        def subject_of(run_name)
          ref = NODE_RUN_NAME.match(run_name)&.[](:node)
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

      # The plan the node is a node of — the node itself for a leaf built alone.
      const :plan, IssueRef
      # The node to build: a leaf, always.
      const :node, IssueRef
      # The node's base refs — its dependencies' PR heads; empty for a root
      # node.
      const :bases, T::Array[String], default: []
      # Who the pass is for (dev#1298): the logins the PR's `Requested by`
      # line names and whose review it asks — derived by the reach's one
      # rule (`Reach#requester_of`) from the node's human assignees, its
      # plan's, the ticking event's sender, else the driver.
      const :requester, Requester
      # The identity the driver drives as (plans#139): what the pass
      # records beside the requester, so a node started by a relay that is
      # not its driver can be seen.
      const :driver, DriverIdentity
      # The dispatch id the driver minted (`<utc instant>-<nonce>`).
      const :id, String
      # The agent model passed through from `--model`; nil leaves the node's own.
      const :model, T.nilable(String), default: nil
      # The driver's run URL, echoed by the node's start comment; nil for a
      # laptop driver.
      const :driver_run, T.nilable(String), default: nil
      # The runner label the job demands beside `self-hosted`.
      const :runner, String
      # The title of the node dispatched — not an input of the workflow,
      # whose job reads the node's body, but what a surface rendering the
      # pass as it runs names it by (the `--local` terminal's nested
      # frame, dev#1152). nil for a dispatch read back from a run's name.
      const :title, T.nilable(String), default: nil
      # Whether the pass reworks the node's existing PR on its branch
      # (dev#1334) rather than building the node afresh — `build-node
      # --rework`, on this machine or dispatched (dev#1339): the stub's
      # `rework` input.
      const :rework, T::Boolean, default: false

      # The name the stub gives the run (`run-name`), from the same inputs.
      #
      # @return [String] `plan build-node <plan> <node> <id>`
      sig { returns(String) }
      def run_name
        "plan build-node #{plan} #{node} #{id}"
      end

      # The concurrency group the stub declares, from the same inputs: one
      # per node, so two dispatches of one node queue behind each other.
      #
      # @return [String] `plan-node-<node>`
      sig { returns(String) }
      def concurrency_group
        "plan-node-#{node}"
      end

      # The dispatch's inputs as `gh workflow run -f` takes them: every key
      # the stub declares — the bases and the requester's logins each
      # joined by a comma — an optional one empty when unset, except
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
          DispatchWorkflow::REQUESTER_INPUT => requester.to_s,
          DispatchWorkflow::DRIVER_INPUT => driver.login,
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

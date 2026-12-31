# typed: strict
# frozen_string_literal: true

require_relative "split_proposal"

module Dev
  module Plan
    # What `dev plan split` hands the agent when its proposal needs
    # repairs: every field only it can put right, and the proposal as it
    # answered, to fix in place. Sent into the session the proposal came
    # from, so the plan is still in front of the agent; the proposal rides
    # along for a provider that cannot load a session. A pure renderer.
    class SplitRepairPrompt
      extend T::Sig

      # @param output [String] the agent's answer as it came
      # @param findings [Array<SplitProposal::Finding>] the repairs
      sig { params(output: String, findings: T::Array[SplitProposal::Finding]).void }
      def initialize(output:, findings:)
        @output = output
        @findings = findings
      end

      # @return [String]
      sig { returns(String) }
      def render
        <<~TEXT
          REPAIR — your proposal was read. These fields need you; nothing else does. Answer with the whole proposal again — one JSON object, the same nodes under the same slugs — with only these put right:
          #{@findings.map { |finding| "- #{finding}" }.join("\n")}

          The rules you were given hold: a sibling is named through "near" or "consumes", never in prose; every field filled; a dependency is a Consumes entry naming a Provides entry.

          YOUR PROPOSAL
          #{@output.strip}
        TEXT
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require_relative "issue_ref"
require_relative "node"

module Dev
  module Plan
    # A mark on an issue that `dev plan resume <ref>` lifts — and a build
    # of the ref before its first pass — with the words each verb says
    # of it: the hold a human set (`held`) and the failure a pass left
    # (`failed`; plans#133, *the failure is a mark on the node*). The
    # exit from either is the one act "this node may run", so the verbs
    # lift every mark the issue carries, `ALL`'s order the order said.
    class ResumableMark
      extend T::Sig

      # @return [String] the label on GitHub
      sig { returns(String) }
      attr_reader :label

      # @return [String] what `resume`'s last line says of it, lifted
      sig { returns(String) }
      attr_reader :resumed

      # @param label [String]
      # @param spin [String] the readback step's line, `%<issue>s` the ref
      # @param dry [String] what a dry build says it would do, `%<issue>s` the ref
      # @param lifted [String] what a build says once it did, `%<issue>s` the ref
      # @param resumed [String] `resume`'s words for it, lifted
      sig { params(label: String, spin: String, dry: String, lifted: String, resumed: String).void }
      def initialize(label:, spin:, dry:, lifted:, resumed:)
        @label = label
        @spin = spin
        @dry = dry
        @lifted = lifted
        @resumed = resumed
      end

      # @param issue [IssueRef]
      # @return [String] the readback step's line
      sig { params(issue: IssueRef).returns(String) }
      def spin(issue)
        format(@spin, issue: issue)
      end

      # @param issue [IssueRef]
      # @return [String] what a dry build says it would do
      sig { params(issue: IssueRef).returns(String) }
      def dry(issue)
        format(@dry, issue: issue)
      end

      # @param issue [IssueRef]
      # @return [String] what a build says once it lifted the mark
      sig { params(issue: IssueRef).returns(String) }
      def lifted(issue)
        format(@lifted, issue: issue)
      end

      HELD = T.let(
        new(
          label: Node::HELD_LABEL,
          spin: "Lifting the hold on %<issue>s",
          dry: "would lift the hold on %<issue>s",
          lifted: "{{v}} lifted the hold on %<issue>s — its nodes may run; a held plan it reaches stays held.",
          resumed: "lifted held",
        ),
        ResumableMark,
      )
      FAILED = T.let(
        new(
          label: Node::FAILED_LABEL,
          spin: "Clearing `failed` on %<issue>s",
          dry: "would clear `failed` on %<issue>s",
          lifted: "{{v}} cleared `failed` on %<issue>s — it may run again.",
          resumed: "cleared failed",
        ),
        ResumableMark,
      )
      # Every mark the verbs lift, in the order they say them.
      ALL = T.let([HELD, FAILED].freeze, T::Array[ResumableMark])
    end
  end
end

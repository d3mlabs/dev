# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "build_record"
require_relative "issue_ref"
require_relative "issues"
require_relative "node"
require_relative "resumable_mark"

module Dev
  module Plan
    # The one application service behind `dev plan hold`/`resume` and the
    # board's `h`, `r`, `p` and `b` (plans#135, *one application service
    # behind the verbs and the keys*): each act is a write to the store
    # or to the driver's record, a readback, and the verdict the readback
    # gives — `Acted`, saying what was written and what the store answers
    # after it, or `Refused`, with the store's or the record's reason.
    # Nothing here speaks: the verb renders the value through the Ui, the
    # board on its footer, so the two cannot answer differently for one
    # node. The readback is what the store answers after the write, never
    # the write's own arguments (plans#135, *a row is set from a guess*);
    # a store that refuses the write is a `Refused`, never a raise, so a
    # key at the board has a footer line and a verb its typed error.
    class BoardActs
      extend T::Sig

      # The four acts, each one write and its readback.
      class Act < T::Enum
        enums do
          # `held` onto an issue: `dev plan hold`, the board's `h`.
          Hold = new("hold")
          # `held` and `failed` off an issue: `dev plan resume`, the board's `r`.
          Resume = new("resume")
          # The driver's `paused` flag set: the board's `p`.
          Pause = new("pause")
          # The driver's `paused` flag lifted: the board's `b`.
          Drive = new("drive")
        end
      end

      # The acts on the driver's record rather than the store: their
      # subject is the driver of the ref, not the ref.
      RECORD_ACTS = T.let([Act::Pause, Act::Drive].freeze, T::Array[Act])

      # What a write the store or the system refused says of each act
      # that can be, before their own words; a drive's removal never raises.
      NOT_DONE = T.let(
        { Act::Hold => "could not be held", Act::Resume => "could not be resumed", Act::Pause => "could not be paused" }.freeze,
        T::Hash[Act, String],
      )

      # An act done: what was written and what the readback says of it.
      class Acted < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :act, Act
        # The issue acted on; the driver's ref for the record's acts.
        const :ref, IssueRef
        # Whether anything was written: false when the readback already
        # stood as asked — an issue already held, one carrying neither mark.
        const :written, T::Boolean
        # The marks a resume lifted, in the order said; empty otherwise.
        const :lifted, T::Array[ResumableMark], default: []

        # What the readback says: `held demo#10`, `demo#10 is already
        # held`, `resumed demo#10 — lifted held and cleared failed`,
        # `demo#10 is neither held nor failed`, `paused the driver of
        # plans#1`, `set the driver of plans#1 driving`.
        #
        # @param from [String, nil] "owner/repo" the ref is shortened against; nil spells it whole
        # @return [String]
        sig { params(from: T.nilable(String)).returns(String) }
        def line(from: nil)
          subject = BoardActs.subject(act, ref, from)
          kind = act
          case kind
          when Act::Hold then written ? "held #{subject}" : "#{subject} is already held"
          when Act::Resume then written ? "resumed #{subject} — #{lifted.map(&:resumed).join(" and ")}" : "#{subject} is neither held nor failed"
          when Act::Pause then "paused #{subject}"
          when Act::Drive then "set #{subject} driving"
          else T.absurd(kind)
          end
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [act, ref, written, lifted]
        end
      end

      # An act refused: the store's or the record's reason, said of the
      # act's subject — a readback that disagrees with the write, or a
      # write the store or the system would not take.
      class Refused < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :act, Act
        # The issue acted on; the driver's ref for the record's acts.
        const :ref, IssueRef
        # Why, said of the subject: `does not carry `held` after the
        # write`, `could not be held — gh api … HTTP 403`.
        const :reason, String

        # @param from [String, nil] "owner/repo" the ref is shortened against; nil spells it whole
        # @return [String] `demo#10 still carries `held` after the write`
        sig { params(from: T.nilable(String)).returns(String) }
        def line(from: nil)
          "#{BoardActs.subject(act, ref, from)} #{reason}"
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [act, ref, reason]
        end
      end

      # What every act answers.
      Result = T.type_alias { T.any(Acted, Refused) }

      class << self
        extend T::Sig

        # Who an act's line is about: the issue, or the driver of the ref
        # for the record's acts.
        #
        # @param act [Act]
        # @param ref [IssueRef]
        # @param from [String, nil] "owner/repo" the ref is shortened against; nil spells it whole
        # @return [String]
        sig { params(act: Act, ref: IssueRef, from: T.nilable(String)).returns(String) }
        def subject(act, ref, from)
          name = from ? ref.relative_to(from) : ref.to_s
          RECORD_ACTS.include?(act) ? "the driver of #{name}" : name
        end
      end

      # @param issues [Issues] the port the label writes and their readbacks go through
      sig { params(issues: Issues).void }
      def initialize(issues:)
        @issues = issues
      end

      # `held` onto an issue — nothing written when its labels already
      # carry it — judged by the labels the store answers after the write.
      #
      # @param ref [IssueRef]
      # @return [Acted, Refused]
      sig { params(ref: IssueRef).returns(Result) }
      def hold(ref)
        return Acted.new(act: Act::Hold, ref: ref, written: false) if @issues.labels(ref).include?(Node::HELD_LABEL)

        after = @issues.add_labels(ref, [Node::HELD_LABEL])
        return Refused.new(act: Act::Hold, ref: ref, reason: "does not carry `#{Node::HELD_LABEL}` after the write") unless after.include?(Node::HELD_LABEL)

        Acted.new(act: Act::Hold, ref: ref, written: true)
      rescue Issues::Error => e
        Refused.new(act: Act::Hold, ref: ref, reason: not_done(Act::Hold, e))
      end

      # `held` and `failed` off an issue, whichever it carries, one
      # readback each in `ResumableMark::ALL`'s order — the first mark
      # the store still answers after its removal is the refusal, the
      # marks after it untouched. Nothing written when it carries neither.
      #
      # @param ref [IssueRef]
      # @return [Acted, Refused]
      sig { params(ref: IssueRef).returns(Result) }
      def resume(ref)
        labels = @issues.labels(ref)
        marks = ResumableMark::ALL.select { |mark| labels.include?(mark.label) }
        return Acted.new(act: Act::Resume, ref: ref, written: false) if marks.empty?

        stuck = marks.find { |mark| @issues.remove_label(ref, mark.label).include?(mark.label) }
        return Refused.new(act: Act::Resume, ref: ref, reason: "still carries `#{stuck.label}` after the write") if stuck

        Acted.new(act: Act::Resume, ref: ref, written: true, lifted: marks)
      rescue Issues::Error => e
        Refused.new(act: Act::Resume, ref: ref, reason: not_done(Act::Resume, e))
      end

      # The driver's flag set — its next pass derives and reports and
      # starts nothing — judged by the flag read back off the record.
      #
      # @param record [BuildRecord] the driver's
      # @return [Acted, Refused]
      sig { params(record: BuildRecord).returns(Result) }
      def pause(record)
        record.pause
        return Refused.new(act: Act::Pause, ref: record.driver.ref, reason: "is not paused after the write") unless record.paused?

        Acted.new(act: Act::Pause, ref: record.driver.ref, written: true)
      rescue SystemCallError => e
        Refused.new(act: Act::Pause, ref: record.driver.ref, reason: not_done(Act::Pause, e))
      end

      # The driver's flag lifted — its next pass dispatches what is ready
      # — judged by the flag read back off the record. The removal itself
      # never raises (a flag it cannot remove is left), so the readback
      # is the one verdict.
      #
      # @param record [BuildRecord] the driver's
      # @return [Acted, Refused]
      sig { params(record: BuildRecord).returns(Result) }
      def drive(record)
        record.unpause
        return Refused.new(act: Act::Drive, ref: record.driver.ref, reason: "is still paused after the write") if record.paused?

        Acted.new(act: Act::Drive, ref: record.driver.ref, written: true)
      end

      private

      # @param act [Act]
      # @param error [StandardError] the store's or the system's refusal of the write
      # @return [String] the refusal, said of the act's subject
      sig { params(act: Act, error: StandardError).returns(String) }
      def not_done(act, error)
        "#{NOT_DONE.fetch(act)} — #{error.message}"
      end
    end
  end
end

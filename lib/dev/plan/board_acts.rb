# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "board_model"
require_relative "build_record"
require_relative "issue_ref"
require_relative "issues"
require_relative "node"
require_relative "resumable_mark"
require_relative "rework_ledger"
require_relative "store"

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
    #
    # An act at a board ends in the same call on what the board shows
    # (dev#1281): handed the board's model, a written act applies its
    # readback to it — the labels the store answered, the flag the
    # record read back — and touches the driver's `wake`, so the driver
    # waiting between passes passes again at once and reads the same
    # facts. A `Refused` changes neither; an act that wrote nothing
    # touches nothing. A verb has no board and no driver to wake: it
    # hands neither, and the act is the write and its verdict alone.
    #
    # A rework (dev#1334) is asked of the driver: the request is a file
    # in its record, written here and read back, that the driver's next
    # pass turns into a `build-node --rework` of a built node whose PR is
    # 💥 conflicting or ❌ red — run on this machine by a local driver,
    # dispatched to the pools by a dispatched one (dev#1339). Nothing of
    # it goes to GitHub.
    #
    # A resume also resets the rework count on the node's PR (dev#1338):
    # the one comment the driver counts its passes in, edited back to
    # none, so the `rework` derivation starts the passes over — the one
    # exit from a cap spent, as from a hold and from a failure.
    class BoardActs
      extend T::Sig

      # The five acts, each one write and its readback.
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
          # A rework request into the driver's record: `dev plan rework`.
          Rework = new("rework")
        end
      end

      # The acts on the driver's record rather than the store: their
      # subject is the driver of the ref, not the ref.
      RECORD_ACTS = T.let([Act::Pause, Act::Drive].freeze, T::Array[Act])

      # What a write the store or the system refused says of each act,
      # before their own words.
      NOT_DONE = T.let(
        {
          Act::Hold => "could not be held", Act::Resume => "could not be resumed",
          Act::Pause => "could not be paused", Act::Drive => "could not be set driving",
          Act::Rework => "could not be asked to rework",
        }.freeze,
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
        # Whether a resume reset the rework count on the node's PR (dev#1338).
        const :count_reset, T::Boolean, default: false

        # What a resume says of the count it reset.
        COUNT_RESET = "reset the rework count"

        # What the readback says: `held demo#10`, `demo#10 is already
        # held`, `resumed demo#10 — lifted held and cleared failed`,
        # `resumed demo#10 — cleared failed and reset the rework count`,
        # `demo#10 is neither held nor failed, and carries no rework
        # count`, `paused the driver of plans#1`, `set the driver of
        # plans#1 driving`, `rework asked for demo#10 — the row follows at
        # the driver's next pass`, `a rework of demo#10 is already asked`.
        #
        # @param from [String, nil] "owner/repo" the ref is shortened against; nil spells it whole
        # @return [String]
        sig { params(from: T.nilable(String)).returns(String) }
        def line(from: nil)
          subject = BoardActs.subject(act, ref, from)
          kind = act
          case kind
          when Act::Hold then written ? "held #{subject}" : "#{subject} is already held"
          when Act::Resume then written ? "resumed #{subject} — #{resumed_words}" : "#{subject} is neither held nor failed, and carries no rework count"
          when Act::Pause then "paused #{subject}"
          when Act::Drive then "set #{subject} driving"
          when Act::Rework then written ? "rework asked for #{subject} — the row follows at the driver's next pass" : "a rework of #{subject} is already asked"
          else T.absurd(kind)
          end
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [act, ref, written, lifted, count_reset]
        end

        private

        # @return [String] what a written resume did: the marks lifted, the count reset, joined by `and`
        sig { returns(String) }
        def resumed_words
          (lifted.map(&:resumed) + (count_reset ? [COUNT_RESET] : [])).join(" and ")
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
      # @param store [Store] the port a rework and a resume read the node's PR through
      sig { params(issues: Issues, store: Store).void }
      def initialize(issues:, store:)
        @issues = issues
        @store = store
        @ledger = T.let(ReworkLedger.new(issues: issues), ReworkLedger)
      end

      # `held` onto an issue — nothing written when its labels already
      # carry it — judged by the labels the store answers after the write.
      #
      # @param ref [IssueRef]
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @param record [BuildRecord, nil] the driver's record whose wake the write touches; none from a verb
      # @return [Acted, Refused]
      sig { params(ref: IssueRef, model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).returns(Result) }
      def hold(ref, model: nil, record: nil)
        return Acted.new(act: Act::Hold, ref: ref, written: false) if @issues.labels(ref).include?(Node::HELD_LABEL)

        after = @issues.add_labels(ref, [Node::HELD_LABEL])
        return Refused.new(act: Act::Hold, ref: ref, reason: "does not carry `#{Node::HELD_LABEL}` after the write") unless after.include?(Node::HELD_LABEL)

        apply_labels(ref, after, model, record)
        Acted.new(act: Act::Hold, ref: ref, written: true)
      rescue Issues::Error, SystemCallError => e
        Refused.new(act: Act::Hold, ref: ref, reason: not_done(Act::Hold, e))
      end

      # `held` and `failed` off an issue, whichever it carries, one
      # readback each in `ResumableMark::ALL`'s order — the first mark
      # the store still answers after its removal is the refusal, the
      # marks after it untouched — then the rework count on its open PR
      # back to none (dev#1338), when one stands. The PR is read before
      # anything is written, so a store that refuses the read refuses the
      # act whole. Nothing written when it carries neither mark and no
      # count.
      #
      # @param ref [IssueRef]
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @param record [BuildRecord, nil] the driver's record whose wake the write touches; none from a verb
      # @return [Acted, Refused]
      sig { params(ref: IssueRef, model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).returns(Result) }
      def resume(ref, model: nil, record: nil)
        pull_request = @store.fetch_leaf(ref).pull_request
        after = @issues.labels(ref)
        marks = ResumableMark::ALL.select { |mark| after.include?(mark.label) }
        stuck = marks.find do |mark|
          after = @issues.remove_label(ref, mark.label)
          after.include?(mark.label)
        end
        return Refused.new(act: Act::Resume, ref: ref, reason: "still carries `#{stuck.label}` after the write") if stuck

        count_reset = !pull_request.nil? && !pull_request.merged? && @ledger.reset(pull_request, node: ref)
        return Acted.new(act: Act::Resume, ref: ref, written: false) if marks.empty? && !count_reset

        # The labels as the store answers them — unchanged when only the count was reset — and the driver woken either way.
        apply_labels(ref, after, model, record)
        Acted.new(act: Act::Resume, ref: ref, written: true, lifted: marks, count_reset: count_reset)
      rescue Issues::Error, Store::UnreadableError, Store::RateLimitedError, SystemCallError => e
        Refused.new(act: Act::Resume, ref: ref, reason: not_done(Act::Resume, e))
      end

      # The driver's flag set — its next pass derives and reports and
      # starts nothing — judged by the flag read back off the record.
      #
      # @param record [BuildRecord] the driver's
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @return [Acted, Refused]
      sig { params(record: BuildRecord, model: T.nilable(BoardModel)).returns(Result) }
      def pause(record, model: nil)
        record.pause
        return Refused.new(act: Act::Pause, ref: record.driver.ref, reason: "is not paused after the write") unless record.paused?

        apply_paused(true, model, record)
        Acted.new(act: Act::Pause, ref: record.driver.ref, written: true)
      rescue SystemCallError => e
        Refused.new(act: Act::Pause, ref: record.driver.ref, reason: not_done(Act::Pause, e))
      end

      # The driver's flag lifted — its next pass dispatches what is ready
      # — judged by the flag read back off the record. The removal itself
      # never raises (a flag it cannot remove is left), so the readback
      # is the verdict; the wake after it may.
      #
      # @param record [BuildRecord] the driver's
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @return [Acted, Refused]
      sig { params(record: BuildRecord, model: T.nilable(BoardModel)).returns(Result) }
      def drive(record, model: nil)
        record.unpause
        return Refused.new(act: Act::Drive, ref: record.driver.ref, reason: "is still paused after the write") if record.paused?

        apply_paused(false, model, record)
        Acted.new(act: Act::Drive, ref: record.driver.ref, written: true)
      rescue SystemCallError => e
        Refused.new(act: Act::Drive, ref: record.driver.ref, reason: not_done(Act::Drive, e))
      end

      # A rework of a node asked of its driver (dev#1334; dispatched under
      # dev#1339): the request written into the record and read back, the
      # driver woken to pick it up. Refused, nothing written, when the
      # node has no open PR, when its PR is a base (a 🧩 patch, ⏳ pending
      # or ✋ mergeable one: a rework is for a 💥 conflicting or ❌ red PR)
      # or when a pass of the node is in flight in the record. Nothing
      # written when the request already stands.
      #
      # @param ref [IssueRef] the node
      # @param record [BuildRecord] the driver's record the request goes into
      # @return [Acted, Refused]
      sig { params(ref: IssueRef, record: BuildRecord).returns(Result) }
      def rework(ref, record:)
        refusal = rework_refusal(ref, record)
        return Refused.new(act: Act::Rework, ref: ref, reason: refusal) if refusal
        return Acted.new(act: Act::Rework, ref: ref, written: false) if record.rework_requested?(ref)

        record.request_rework(ref)
        return Refused.new(act: Act::Rework, ref: ref, reason: "does not carry a rework request after the write") unless record.rework_requested?(ref)

        record.wake
        Acted.new(act: Act::Rework, ref: ref, written: true)
      rescue Store::UnreadableError, Store::RateLimitedError, SystemCallError => e
        Refused.new(act: Act::Rework, ref: ref, reason: not_done(Act::Rework, e))
      end

      private

      # Why a rework of the node is not to be asked, if it is not.
      #
      # @param ref [IssueRef] the node
      # @param record [BuildRecord] the driver's record
      # @return [String, nil] the reason, said of the node; nil when a rework may be asked
      # @raise [Store::UnreadableError, Store::RateLimitedError] the store's refusal of the node's read
      sig { params(ref: IssueRef, record: BuildRecord).returns(T.nilable(String)) }
      def rework_refusal(ref, record)
        pull_request = @store.fetch_leaf(ref).pull_request
        return "has no open PR to rework" if pull_request.nil? || pull_request.merged?

        standing = pull_request.standing
        return "has a PR whose standing is #{standing.serialize}, not conflicting or red — nothing to rework" unless standing.reworkable?

        in_flight = record.runs.find { |run| run.ref == ref && !run.completed? }
        return "has a pass in flight (#{in_flight.dispatch_id}) — ask again once it ends" if in_flight

        nil
      end

      # A written label act landed on the board (dev#1281): the store's
      # readback onto the model, the driver woken.
      #
      # @param ref [IssueRef] the node written
      # @param labels [Array<String>] the labels the store answered after the write
      # @param model [BoardModel, nil] the board's model; none from a verb
      # @param record [BuildRecord, nil] the driver's record; none from a verb
      # @return [void]
      sig { params(ref: IssueRef, labels: T::Array[String], model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).void }
      def apply_labels(ref, labels, model, record)
        model&.apply_labels(ref, labels)
        record&.wake
      end

      # A written flag act landed on the board (dev#1281): the record's
      # readback onto the model, the driver woken.
      #
      # @param paused [Boolean] the flag as the record read it back
      # @param model [BoardModel, nil] the board's model; none from a verb
      # @param record [BuildRecord] the driver's record
      # @return [void]
      sig { params(paused: T::Boolean, model: T.nilable(BoardModel), record: BuildRecord).void }
      def apply_paused(paused, model, record)
        model&.apply_paused(paused)
        record.wake
      end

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

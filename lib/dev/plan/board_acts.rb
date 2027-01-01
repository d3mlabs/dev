# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "board_model"
require_relative "build_record"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "issues"
require_relative "node"
require_relative "reach"
require_relative "resumable_mark"
require_relative "rework_ledger"
require_relative "store"

module Dev
  module Plan
    # The one application service behind `dev plan hold`/`resume` and the
    # board's `h`, `r`, `p`, `b`, `a` and `u` (plans#135, *one application service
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
    # A rework (plans#128, *a hand's request is the `rework` label on the
    # node*) is asked of the node: the `rework` label, written here as
    # `hold` writes `held` and read back, that whichever driver next
    # derives the node — this machine's, the pool's, a one-tick handler's
    # — turns into a `build-node --rework` of a built node whose PR is 💥
    # conflicting or ❌ red, lifting the label as it dispatches. The act
    # knows no driver: a node with no driver running carries the ask
    # until one passes.
    #
    # A resume also resets the rework count on the node's PR (dev#1338):
    # the one comment the driver counts its passes in, edited back to
    # none, so the `rework` derivation starts the passes over — the one
    # exit from a cap spent, as from a hold and from a failure.
    #
    # Driving is claiming (plans#139; dev#1296): `drive` is what `dev
    # plan build <ref>` and the board's `b` both do before anything
    # runs — the ref assigned to the driving identity when nobody drives
    # it, judged by the driver derived from the assignees read back;
    # refused, naming the login, when another identity does; the ref's
    # marks lifted; a driver's `paused` flag lifted. `open` claims
    # nothing: a plan opens as it is, for `b` to claim.
    #
    # Handing is assigning (plans#139, *the driver is the assignee*;
    # dev#1299): `assign` is the board's `a` — the org's build user onto
    # a row's assignees, so the org's relays drive the row's plan or
    # node, no hold lifted (`r` does that, and each is an event a relay
    # ticks on) — and `release` its `u`: the driving identity among the
    # row's own assignees taken off, so a node inherits its plan's
    # driver again and a root becomes nobody's. Each is judged by the
    # assignees read back, applied to the model, and wakes the driver —
    # whose next pass puts the row's `state` event, the login on it, on
    # the stream.
    class BoardActs
      extend T::Sig

      # The seven acts, each one write and its readback.
      class Act < T::Enum
        enums do
          # `held` onto an issue: `dev plan hold`, the board's `h`.
          Hold = new("hold")
          # `held` and `failed` off an issue: `dev plan resume`, the board's `r`.
          Resume = new("resume")
          # The driver's `paused` flag set: the board's `p`.
          Pause = new("pause")
          # Driving from an issue — the claim, its marks lifted, the
          # driver's `paused` flag lifted: `dev plan build`, the board's `b`.
          Drive = new("drive")
          # `rework` onto a node: `dev plan rework`, the board's `x`.
          Rework = new("rework")
          # The org's build user onto an issue's assignees: the board's `a`.
          Assign = new("assign")
          # The driving identity off an issue's own assignees: the board's `u`.
          Release = new("release")
        end
      end

      # The acts on the driver's record rather than the store: their
      # subject is the driver of the ref, not the ref.
      RECORD_ACTS = T.let([Act::Pause].freeze, T::Array[Act])

      # What a write the store or the system refused says of each act,
      # before their own words.
      NOT_DONE = T.let(
        {
          Act::Hold => "could not be held", Act::Resume => "could not be resumed",
          Act::Pause => "could not be paused", Act::Drive => "could not be driven from",
          Act::Rework => "could not be asked to rework",
          Act::Assign => "could not be handed to `#{DriverIdentity::BUILD_USER_LOGIN}`", Act::Release => "could not be released",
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
        # The marks a resume or a drive lifted, in the order said; empty otherwise.
        const :lifted, T::Array[ResumableMark], default: []
        # Whether a resume reset the rework count on the node's PR (dev#1338).
        const :count_reset, T::Boolean, default: false
        # The identity a drive claimed the ref for (plans#139, *driving
        # is claiming*); nil when the identity already drove it.
        const :claimed, T.nilable(DriverIdentity), default: nil
        # The identity a release took off the ref's assignees (dev#1299);
        # nil when the ref had no driver of its own to release.
        const :released, T.nilable(DriverIdentity), default: nil

        # What a resume says of the count it reset.
        COUNT_RESET = "reset the rework count"

        # What the readback says: `held demo#10`, `demo#10 is already
        # held`, `resumed demo#10 — lifted held and cleared failed`,
        # `resumed demo#10 — cleared failed and reset the rework count`,
        # `demo#10 is neither held nor failed, and carries no rework
        # count`, `paused the driver of plans#1`, `driving plans#1 —
        # claimed for `jp` and lifted held`, `driving plans#1`, `plans#1
        # is already driven, and carries no mark`, `rework asked for
        # demo#10 — the row follows at the driver's next pass`, `a
        # rework of demo#10 is already asked`, `handed demo#10 to
        # `d3mlabs-buildhost``, `demo#10 is already handed to
        # `d3mlabs-buildhost``, `released demo#10 from `jp``, `demo#10
        # has no driver of its own to release`.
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
          when Act::Drive then written ? "driving #{subject}#{driven_words}" : "#{subject} is already driven, and carries no mark"
          when Act::Rework then written ? "rework asked for #{subject} — the row follows at the driver's next pass" : "a rework of #{subject} is already asked"
          when Act::Assign then written ? "handed #{subject} to `#{DriverIdentity::BUILD_USER_LOGIN}`" : "#{subject} is already handed to `#{DriverIdentity::BUILD_USER_LOGIN}`"
          when Act::Release then released_words(subject)
          else T.absurd(kind)
          end
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [act, ref, written, lifted, count_reset, claimed, released]
        end

        private

        # @return [String] what a written resume did: the marks lifted, the count reset, joined by `and`
        sig { returns(String) }
        def resumed_words
          (lifted.map(&:resumed) + (count_reset ? [COUNT_RESET] : [])).join(" and ")
        end

        # @return [String] what a drive wrote to the issue, after a dash — the
        #   claim, the marks lifted — or nothing when it wrote only the driver's flag
        sig { returns(String) }
        def driven_words
          identity = claimed
          words = (identity ? ["claimed for `#{identity.login}`"] : []) + lifted.map(&:resumed)
          words.empty? ? "" : " — #{words.join(" and ")}"
        end

        # @param subject [String] the issue, as the line names it
        # @return [String] what a release did: whom it took off, or that the issue had no driver of its own
        sig { params(subject: String).returns(String) }
        def released_words(subject)
          identity = released
          identity ? "released #{subject} from `#{identity.login}`" : "#{subject} has no driver of its own to release"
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
        # write`, `could not be held — gh api … HTTP 403`, `is driven by
        # `jp``.
        const :reason, String
        # The identity that drives the ref when that is the refusal
        # (plans#139, *driving is claiming*): what a verb raises its
        # driven-by error on; nil for every other reason.
        const :driver, T.nilable(DriverIdentity), default: nil

        # @param from [String, nil] "owner/repo" the ref is shortened against; nil spells it whole
        # @return [String] `demo#10 still carries `held` after the write`
        sig { params(from: T.nilable(String)).returns(String) }
        def line(from: nil)
          "#{BoardActs.subject(act, ref, from)} #{reason}"
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [act, ref, reason, driver]
        end
      end

      # What lifting an issue's marks left: the marks it carried, the
      # labels the store last answered, and the mark it still carries
      # after its removal, if one — the marks after that one untouched.
      class Lift < T::Struct
        const :marks, T::Array[ResumableMark]
        const :after, T::Array[String]
        const :stuck, T.nilable(ResumableMark)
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
        lift = lift_marks(ref)
        stuck = lift.stuck
        return Refused.new(act: Act::Resume, ref: ref, reason: "still carries `#{stuck.label}` after the write") if stuck

        count_reset = !pull_request.nil? && !pull_request.merged? && @ledger.reset(pull_request, node: ref)
        return Acted.new(act: Act::Resume, ref: ref, written: false) if lift.marks.empty? && !count_reset

        # The labels as the store answers them — unchanged when only the count was reset — and the driver woken either way.
        apply_labels(ref, lift.after, model, record)
        Acted.new(act: Act::Resume, ref: ref, written: true, lifted: lift.marks, count_reset: count_reset)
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

      # Driving from a ref (plans#139, *driving is claiming*; dev#1296),
      # in the sequence *a tick* gives: the ref's driver read off the
      # reach — its own driving assignee, else its nearest ancestor's —
      # and when it is nobody's, the identity assigned to it and judged
      # by the driver the assignees read back derive (a race the other
      # relay won reads back as theirs); another identity's is refused
      # naming the login, nothing written; the identity's own is nothing
      # to claim. Then the ref's marks lifted as `resume` lifts them,
      # one readback each; then, for a driver's record, its `paused`
      # flag lifted and read back (the removal itself never raises — a
      # flag it cannot remove is left — so the readback is the verdict),
      # and the driver woken, so its next pass reads what was written.
      # `dev plan build <ref>` and the board's `b` are both this call.
      #
      # @param ref [IssueRef] the plan, sub-plan or leaf to drive from
      # @param identity [DriverIdentity] the identity driving
      # @param reach [Reach] the ref's reach, as the store last read it — where the ref's driver is derived
      # @param model [BoardModel, nil] the board's model the readbacks are applied to; none from a verb
      # @param record [BuildRecord, nil] the driver's record whose flag is lifted and whose wake is touched; none from a verb
      # @return [Acted, Refused]
      # @raise [KeyError] a ref the reach never loaded
      sig do
        params(ref: IssueRef, identity: DriverIdentity, reach: Reach, model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).returns(Result)
      end
      def drive(ref, identity:, reach:, model: nil, record: nil)
        driver = reach.driver_of(ref)
        return Refused.new(act: Act::Drive, ref: ref, reason: "is driven by `#{driver.login}`", driver: driver) if driver && driver != identity

        claimed = driver.nil? ? claim(ref, identity, model) : nil
        return claimed if claimed.is_a?(Refused)

        lift = lift_marks(ref)
        stuck = lift.stuck
        return Refused.new(act: Act::Drive, ref: ref, reason: "still carries `#{stuck.label}` after the write") if stuck

        model&.apply_labels(ref, lift.after) unless lift.marks.empty?
        if record
          record.unpause
          return Refused.new(act: Act::Drive, ref: ref, reason: "is still paused after the write") if record.paused?

          model&.apply_paused(false)
          record.wake
        end
        Acted.new(act: Act::Drive, ref: ref, written: !claimed.nil? || !lift.marks.empty? || !record.nil?, lifted: lift.marks, claimed: claimed)
      rescue Issues::Error, SystemCallError => e
        Refused.new(act: Act::Drive, ref: ref, reason: not_done(Act::Drive, e))
      end

      # A rework of a node asked of whichever driver next derives it
      # (plans#128): `rework` onto the node — nothing written when its
      # labels already carry it — judged by the labels the store answers
      # after the write, as `hold` is. Refused, nothing written, when the
      # node has no open PR or its PR is a base (a 🧩 patch, ⏳ pending
      # or ✋ mergeable one: a rework is for a 💥 conflicting or ❌ red
      # PR). Nothing here asks after a driver: the label waits on the
      # node for one.
      #
      # @param ref [IssueRef] the node
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @param record [BuildRecord, nil] the driver's record whose wake the write touches; none from a verb
      # @return [Acted, Refused]
      sig { params(ref: IssueRef, model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).returns(Result) }
      def rework(ref, model: nil, record: nil)
        refusal = rework_refusal(ref)
        return Refused.new(act: Act::Rework, ref: ref, reason: refusal) if refusal
        return Acted.new(act: Act::Rework, ref: ref, written: false) if @issues.labels(ref).include?(Node::REWORK_LABEL)

        after = @issues.add_labels(ref, [Node::REWORK_LABEL])
        return Refused.new(act: Act::Rework, ref: ref, reason: "does not carry `#{Node::REWORK_LABEL}` after the write") unless after.include?(Node::REWORK_LABEL)

        apply_labels(ref, after, model, record)
        Acted.new(act: Act::Rework, ref: ref, written: true)
      rescue Issues::Error, Store::UnreadableError, Store::RateLimitedError, SystemCallError => e
        Refused.new(act: Act::Rework, ref: ref, reason: not_done(Act::Rework, e))
      end

      # A plan or node handed to the org's build user (plans#139, *the
      # driver is the assignee*; dev#1299): `BUILD_USER_LOGIN` onto the
      # ref's assignees beside whoever is there — the build user among
      # them is the driver, whoever else is — judged by the assignees
      # read back; the port refuses a readback without it. No hold is
      # lifted: the hand-off and the resume are two events, and `r` is
      # the other. Nothing written when the ref's own assignees already
      # carry the build user. The login is a constant, not a setting: a
      # deployment that drives as another identity still hands work to
      # the org's agent.
      #
      # @param ref [IssueRef] the plan, sub-plan or leaf handed
      # @param reach [Reach] the ref's reach, as the store last read it — where the ref's own assignees are read
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @param record [BuildRecord, nil] the driver's record whose wake the write touches; none from a verb
      # @return [Acted, Refused]
      # @raise [KeyError] a ref the reach never loaded
      sig { params(ref: IssueRef, reach: Reach, model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).returns(Result) }
      def assign(ref, reach:, model: nil, record: nil)
        login = DriverIdentity::BUILD_USER_LOGIN
        return Acted.new(act: Act::Assign, ref: ref, written: false) if reach.node(ref).assignees.include?(login)

        after = @issues.assign(ref, login)
        apply_assignees(ref, after, model, record)
        Acted.new(act: Act::Assign, ref: ref, written: true)
      rescue Issues::Error, SystemCallError => e
        Refused.new(act: Act::Assign, ref: ref, reason: not_done(Act::Assign, e))
      end

      # A plan or node released from its driver (dev#1299): the driving
      # identity among the ref's own assignees — `DriverIdentity.among`,
      # the build user when it is there, else the one assignee listed —
      # taken off, judged by the assignees read back; the port refuses a
      # readback that still lists it. A node then inherits its plan's
      # driver again; a root becomes nobody's. Nothing written for a ref
      # with no driver of its own — one whose driver is inherited.
      #
      # @param ref [IssueRef] the plan, sub-plan or leaf released
      # @param reach [Reach] the ref's reach, as the store last read it — where the ref's own assignees are read
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @param record [BuildRecord, nil] the driver's record whose wake the write touches; none from a verb
      # @return [Acted, Refused]
      # @raise [KeyError] a ref the reach never loaded
      sig { params(ref: IssueRef, reach: Reach, model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).returns(Result) }
      def release(ref, reach:, model: nil, record: nil)
        driver = DriverIdentity.among(reach.node(ref).assignees)
        return Acted.new(act: Act::Release, ref: ref, written: false) if driver.nil?

        after = @issues.unassign(ref, driver.login)
        apply_assignees(ref, after, model, record)
        Acted.new(act: Act::Release, ref: ref, written: true, released: driver)
      rescue Issues::Error, SystemCallError => e
        Refused.new(act: Act::Release, ref: ref, reason: not_done(Act::Release, e))
      end

      private

      # The claim: the identity assigned to the ref, judged by the driver
      # the assignees read back derive (`DriverIdentity.among`, the rule
      # every relay reads a node's driver by). Another identity there
      # after the write — a relay that claimed first, a human the store
      # listed between the read and the write — is theirs, not ours.
      #
      # @param ref [IssueRef] the ref nobody drives
      # @param identity [DriverIdentity] the identity claiming it
      # @param model [BoardModel, nil] the board's model the readback is applied to; none from a verb
      # @return [DriverIdentity, Refused] the identity, now the ref's driver; or the refusal naming whose it is
      # @raise [Issues::Error] the store's refusal of the write, or a readback without the login
      sig { params(ref: IssueRef, identity: DriverIdentity, model: T.nilable(BoardModel)).returns(T.any(DriverIdentity, Refused)) }
      def claim(ref, identity, model)
        after = @issues.assign(ref, identity.login)
        other = DriverIdentity.among(after)
        return Refused.new(act: Act::Drive, ref: ref, reason: "is driven by `#{other}` after the write", driver: other) unless other == identity

        # The drive wakes the driver itself, once its flag is lifted.
        apply_assignees(ref, after, model, nil)
        identity
      end

      # The marks the ref carries lifted, one readback each in
      # `ResumableMark::ALL`'s order: the first mark the store still
      # answers after its removal stops the lifting, the marks after it
      # untouched.
      #
      # @param ref [IssueRef]
      # @return [Lift] the marks carried, the labels last answered, the mark stuck if one
      # @raise [Issues::Error] the store's refusal of a read or a write
      sig { params(ref: IssueRef).returns(Lift) }
      def lift_marks(ref)
        after = @issues.labels(ref)
        marks = ResumableMark::ALL.select { |mark| after.include?(mark.label) }
        stuck = marks.find do |mark|
          after = @issues.remove_label(ref, mark.label)
          after.include?(mark.label)
        end
        Lift.new(marks: marks, after: after, stuck: stuck)
      end

      # Why a rework of the node is not to be asked, if it is not.
      #
      # @param ref [IssueRef] the node
      # @return [String, nil] the reason, said of the node; nil when a rework may be asked
      # @raise [Store::UnreadableError, Store::RateLimitedError] the store's refusal of the node's read
      sig { params(ref: IssueRef).returns(T.nilable(String)) }
      def rework_refusal(ref)
        pull_request = @store.fetch_leaf(ref).pull_request
        return "has no open PR to rework" if pull_request.nil? || pull_request.merged?

        standing = pull_request.standing
        return "has a PR whose standing is #{standing.serialize}, not conflicting or red — nothing to rework" unless standing.reworkable?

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

      # A written assignee act landed on the board (plans#139; dev#1299):
      # the store's readback onto the model — every row derived again, so
      # the driver column reads the hand-off as the driver's next pass
      # will — and the driver woken, so that pass, and the row's `state`
      # event with the login, follow within a tick.
      #
      # @param ref [IssueRef] the node written
      # @param assignees [Array<String>] the assignees the store answered after the write
      # @param model [BoardModel, nil] the board's model; none from a verb
      # @param record [BuildRecord, nil] the driver's record; none from a verb, and none from a drive, which wakes it itself
      # @return [void]
      sig { params(ref: IssueRef, assignees: T::Array[String], model: T.nilable(BoardModel), record: T.nilable(BuildRecord)).void }
      def apply_assignees(ref, assignees, model, record)
        model&.apply_assignees(ref, assignees)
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

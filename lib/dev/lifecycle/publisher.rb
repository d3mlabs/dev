# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "artifact_kind"
require_relative "deployment"
require_relative "head_strategy"
require_relative "publisher_flag"
require_relative "receipt"
require_relative "shipment"
require_relative "track"

module Dev
  module Lifecycle
    # The protocol port of a channel: ships the selected archives to the
    # destination. Two kinds stand behind it: a script (the channel's `run:`
    # line) and an integration's publisher, contributed by the lock through
    # its registry entry. Dev's stage is the same over both: it selects the
    # archives, checks them, hands them over with the track and records
    # what happened. The port owns its own credentials; nothing of them is
    # in dev.yml.
    #
    # Two constraints hold for every publisher. The archives are read-only
    # input: unpack and wrap, never rebuild or alter. The Receipt is the
    # output: what dev records of the upload is the receipt plus what dev
    # knew going in. Whatever a publisher materialises lives in its scratch,
    # the channel's own directory under the project's store (Store#scratch).
    #
    # Every channel also has a **head** — what the channel answers when
    # asked for a series and nothing finer — and the port declares how its
    # destination keeps it (HeadStrategy): a pointer `deploy` moves, or
    # versions dev computes the head over (Head.derive). The rule that
    # `release` never moves a head and `deploy` moves exactly one is dev's
    # on every channel; the declaration is what gives it a mechanism.
    #
    # A dry run asks the port for a **preview** — what the destination
    # holds and what this deploy would move there — and ships nothing. The
    # port's default previews nothing: most destinations are not read
    # back, and the verb's report of the selection is the dry run's whole
    # story; a pointed channel that reads its heads back says so here.
    #
    # A channel whose head *is* the forge's latest designation says so
    # (#owns_release_designation?): the cut then leaves that designation
    # alone, since `deploy` moves it. The verbs are identical over every
    # publisher, so `release` learns this from the hook, never from a
    # channel's name.
    #
    # Whether a tree is **complete for the destination** is the
    # destination's to say (#accept!): `package` presents the tree about
    # to be archived to every channel that will receive the build, and a
    # publisher whose destination installs the tree by rules of its own
    # refuses an incomplete one there, naming the gap — before the archive
    # exists, not on the host installing it. The default accepts every
    # tree: most destinations take the archive as the bytes it is.
    #
    # A destination that takes more than the channel's options from dev.yml
    # — a wait, a target of its own — adds **flags** to `deploy <channel>`
    # (#flags): each sets one option for the deploy at hand, and the verb
    # merges the value into the channel's options before asking anything
    # of the publisher, so the publisher reads one vocabulary. And a
    # destination that can be read back after a deploy says what it
    # holds now (#status): `dev deploy status` prints each channel's
    # record from the ledger, then whatever its publisher reads of the
    # destination for that record — the default reads nothing.
    module Publisher
      extend T::Sig
      extend T::Helpers
      abstract!

      # A publish that did part of its work and must end non-zero: what
      # it did is the receipt, recorded as the failed deploy's facts, and
      # the message is why it is not whole. A publisher raises it after
      # its writes; the verb records the receipt with the failure, then
      # lets it bubble.
      class IncompleteError < RuntimeError
        extend T::Sig

        sig { returns(Receipt) }
        attr_reader :receipt

        # @param message [String] why the deploy is not whole
        # @param receipt [Receipt] what landed, facts included
        sig { params(message: String, receipt: Receipt).void }
        def initialize(message, receipt:)
          super(message)
          @receipt = receipt
        end
      end

      # How the destination keeps its head. A fact about the destination,
      # fixed for the channel's kind, so no arguments: a publisher answers
      # the same whatever is shipped.
      #
      # @return [HeadStrategy]
      sig { abstract.returns(HeadStrategy) }
      def head_strategy; end

      # What the destination takes: the artifact kinds a shipment may be.
      # Nil, the default, is any file — a forge release's asset. A fact
      # about the destination, so no arguments; the channel binder
      # matches it against each accepted target's PackagerSpec#produces
      # when the project loads (dev#552), and a publisher still checks
      # the file it is handed, since a script's output is known only then.
      #
      # @return [Array<ArtifactKind>, nil]
      sig { overridable.returns(T.nilable(T::Array[ArtifactKind])) }
      def takes
        nil
      end

      # Whether the forge's latest designation on the project's releases
      # is this channel's head. False by default: most destinations are
      # elsewhere than the project's own release archive, and the cut
      # designates its release latest as it always has. A fact about the
      # destination, like the head strategy, so no arguments.
      #
      # @return [Boolean]
      sig { overridable.returns(T::Boolean) }
      def owns_release_designation?
        false
      end

      # Ship the selected archives — one per accepted build the channel
      # resolved — to the destination, on the track the source decided.
      #
      # @param shipments [Array<Shipment>] in the channel's accept order
      # @param channel [Channel] the destination, for the env and the messages
      # @param track [Track] testing for archives from the store, live for a release's
      # @param scratch [Pathname] the channel's scratch directory in the store; may not exist yet
      # @return [Receipt] what the publisher says of the upload
      sig { abstract.params(shipments: T::Array[Shipment], channel: Channel, track: Track, scratch: Pathname).returns(Receipt) }
      def publish(shipments, channel:, track:, scratch:); end

      # What a dry run reports of the destination before anything ships:
      # in the publisher's words, what it holds now and what shipping
      # these shipments would move there (a pointed channel's heads and
      # the candidate). Reads only; nothing is written. Nothing by
      # default.
      #
      # @param shipments [Array<Shipment>] what the verb selected, in the channel's accept order
      # @param channel [Channel] the destination
      # @param track [Track] the track the shipments would ship on
      # @return [Array<String>] one fact per line; empty when the publisher reads nothing back
      sig { overridable.params(shipments: T::Array[Shipment], channel: Channel, track: Track).returns(T::Array[String]) }
      def preview(shipments, channel:, track:)
        _ = [shipments, channel, track]
        []
      end

      # Accept or refuse the tree `package` is about to archive for this
      # channel: the files as they will ship, after the packager's
      # selection and before anything is written. A refusal is the
      # publisher's own typed error, naming the channel and the gap.
      # Accepts everything by default.
      #
      # @param tree [Pathname] the tree as it will be archived
      # @param channel [Channel] the destination, for the refusal's words
      # @return [void]
      # @raise [StandardError] the publisher's refusal
      sig { overridable.params(tree: Pathname, channel: Channel).void }
      def accept!(tree, channel:)
        _ = [tree, channel]
      end

      # The flags this publisher adds to `deploy <channel>`, each setting
      # one of its options for the deploy at hand. None by default: most
      # destinations take their configuration from dev.yml alone.
      #
      # @return [Array<PublisherFlag>]
      sig { overridable.returns(T::Array[PublisherFlag]) }
      def flags
        []
      end

      # What the destination says now of a recorded deploy: one fact per
      # line, in the publisher's words, read back from the destination —
      # what `dev deploy status` prints under the channel's headline.
      # Nothing by default: most destinations are not read back, and the
      # ledger's record is the whole status.
      #
      # @param deployment [Deployment] the channel's latest record, as the ledger holds it
      # @return [Array<String>] one fact per line; empty when the publisher reads nothing back
      sig { overridable.params(deployment: Deployment).returns(T::Array[String]) }
      def status(deployment)
        _ = deployment
        []
      end
    end
  end
end

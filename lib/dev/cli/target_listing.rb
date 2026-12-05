# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "target_dispatcher"
require_relative "command"

module Dev
  module Cli
    # What `dev help build`, `dev help run` and `dev help package` list,
    # and what Tab completion offers after them: every target the
    # project's declarations derive, in declaration order — the first is
    # the bare verb's default — each with the placement its declaration
    # declares for it, and a note when this machine cannot produce it
    # there (a host target of another platform). The placement comes from the same dispatcher the
    # verbs run through, so the column and the run agree. A verb whose
    # caveat differs (`run`: the placement does not execute the platform)
    # passes its own note.
    #
    # The declarations and the dispatcher are fixed for a run and
    # constructor-owned.
    class TargetListing
      extend T::Sig

      HEADING = "Targets"

      # A verb's caveat on one target's row; nil for none.
      Note = T.type_alias { T.proc.params(target: Lifecycle::Target).returns(T.nilable(String)) }

      # @param targets [Array<Lifecycle::TargetDeclaration>] in declaration order
      # @param dispatcher [TargetDispatcher]
      sig { params(targets: T::Array[Lifecycle::TargetDeclaration], dispatcher: TargetDispatcher).void }
      def initialize(targets:, dispatcher:)
        @targets = targets
        @dispatcher = dispatcher
        @host_note = T.let(->(target) { @dispatcher.buildable_here?(target) ? nil : "(#{target.platform} only)" }, Note)
      end

      # The section for a verb's usage.
      #
      # @param targets [Array<Lifecycle::TargetDeclaration>] the declarations the verb acts
      #   on — every one for `build`, the packageable ones for `package`,
      #   the runnable ones for `run`
      # @param note [Proc] the verb's caveat per target; the host note
      #   (this machine cannot produce the target) unless given
      # @return [LifecycleCommand::Listing]
      sig { params(targets: T::Array[Lifecycle::TargetDeclaration], note: Note).returns(LifecycleCommand::Listing) }
      def listing(targets: @targets, note: @host_note)
        listing_of(targets.flat_map(&:targets), note:)
      end

      # The section for a verb acting on a fixed set of targets rather than
      # on whole declarations — the release's targets (`dev help release`).
      #
      # @param targets [Array<Lifecycle::Target>] in the order the verb acts on them
      # @param heading [String]
      # @param note [Proc] as for #listing
      # @return [LifecycleCommand::Listing]
      sig { params(targets: T::Array[Lifecycle::Target], heading: String, note: Note).returns(LifecycleCommand::Listing) }
      def listing_of(targets, heading: HEADING, note: @host_note)
        LifecycleCommand::Listing.new(heading:, subjects: targets.map { |target| subject(target, note:) })
      end

      # What Tab offers after the verb: every target's fully-qualified
      # name, in declaration order. A pattern is not offered — one that
      # spans several targets is refused, and one that leaves one is
      # spelled by the name it leaves.
      #
      # @param targets [Array<Lifecycle::TargetDeclaration>] as for #listing
      # @return [Array<String>]
      sig { params(targets: T::Array[Lifecycle::TargetDeclaration]).returns(T::Array[String]) }
      def completions(targets: @targets)
        targets.flat_map(&:targets).map(&:name)
      end

      private

      # One target's row: its name, its declaration's description, its placement —
      # left unbound (no column) when the lock could not place it at load, as
      # a command's row is — and the verb's note on it.
      #
      # @param target [Lifecycle::Target]
      # @param note [Proc] as for #listing
      # @return [LifecycleCommand::Subject]
      sig { params(target: Lifecycle::Target, note: Note).returns(LifecycleCommand::Subject) }
      def subject(target, note:)
        return LifecycleCommand::Subject.new(name: target.name, desc: target.declaration.desc) unless @dispatcher.bound?(target)

        placement = @dispatcher.placement_for(target)
        LifecycleCommand::Subject.new(name: target.name, desc: target.declaration.desc, placement:, note: note.call(target))
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/ui"
require_relative "admission"
require_relative "brew_repository"
require_relative "carried_workflows"
require_relative "dependency"
require_relative "integration"
require_relative "integration_kind"
require_relative "locker"
require_relative "lockfile"
require_relative "lockfile_store"
require_relative "package_id"
require_relative "pin_service"
require_relative "resolver"
require_relative "scoped_declaration"
require_relative "selection_rule"

module Dev
  module Deps
    # The domain service over the project's lock: writes it from the
    # manifest's declarations (lock, lock_all) and reads it against them
    # (drift). The lock itself is a value (Lockfile); the file is the
    # store's (LockfileStore).
    #
    # A lock is a merge into the lock on disk. The declarations given are
    # resolved — with what their integrations need — and their pins replace
    # the lock's; every other pin the manifest still asks for stays
    # verbatim; a pin nothing asks for is dropped. `lock_all` gives every
    # declaration, so every pin is today's; `lock` with some of them moves
    # those and what they need, and no other.
    #
    # Provenance — a pin's `source`, and metadata that records where it was
    # resolved from rather than what it is (brew's `tap_commit`) — moves
    # only when the pin does: a re-resolved pin whose facts are the lock's
    # keeps the lock's provenance, so a lock that changes no version
    # changes no lock line.
    #
    # Inside one lock, in order: the interpreters among the declarations
    # resolve and install first, so the lockers that follow run under the
    # Ruby the lock is about to pin (a fresh checkout has no .shadowenv.d
    # yet); each integration's locker solves its whole set, floating the
    # declarations given; the resolution runs; the merge; each
    # integration's say in the lock (Integration#lock); the write; last,
    # the workflow files the manifest's carrying rows bring in, rendered
    # beside the lock at the versions it now pins (CarriedWorkflows).
    class LockfileService
      extend T::Sig

      # Metadata that records where a pin was resolved from rather than
      # what it is. It rides with the pin's source, and a re-resolved pin
      # whose facts did not change keeps the lock's.
      PROVENANCE_KEYS = T.let([BrewRepository::TAP_COMMIT].freeze, T::Array[String])

      # One difference between the lock written and the lock it replaced:
      # a pin added (`from` nil), moved, or dropped (`to` nil), with the
      # rule that chose the version it moved to, where one did (an
      # addressed pin has none: the author chose).
      class Move < T::Struct
        const :id, PackageId
        const :from, T.nilable(String)
        const :to, T.nilable(String)
        const :rule, T.nilable(SelectionRule), default: nil
      end

      # The lock written and the lock it replaced; what changed is the
      # difference between the two.
      class Outcome < T::Struct
        extend T::Sig

        const :lockfile, Lockfile
        const :previous, Lockfile

        # @return [Boolean] whether the lock written is the lock there was
        sig { returns(T::Boolean) }
        def current?
          lockfile == previous
        end

        # The pins that differ between the two locks, by identity: added
        # and moved in the written lock's order, then dropped in the
        # previous lock's.
        #
        # @return [Array<Move>]
        sig { returns(T::Array[Move]) }
        def moves
          before = previous.pins.to_h { |pin| [pin.id, pin] }
          changed = lockfile.pins.filter_map do |pin|
            prior = before[pin.id]
            next if prior && prior.version == pin.version

            Move.new(id: pin.id, from: prior&.version, to: pin.version, rule: pin.rule)
          end
          dropped = previous.pins.filter_map do |pin|
            next if lockfile.pin(pin.id)

            Move.new(id: pin.id, from: pin.version, to: nil)
          end
          changed + dropped
        end
      end

      # How the lock on disk stands against the manifest: the declarations
      # no pin answers, and the pins no declaration asks for.
      class Drift < T::Struct
        extend T::Sig

        # Whether the project was ever locked; with no lock, every
        # declaration is unanswered.
        const :locked, T::Boolean
        const :unanswered, T::Array[ScopedDeclaration]
        const :orphans, T::Array[Dependency]
        # The lockers' own files out of step with what a lock would write
        # (Locker#stale), relative to the project root.
        const :stale, T::Array[String], default: []

        # @return [Boolean] whether the lock answers the manifest exactly
        sig { returns(T::Boolean) }
        def none?
          unanswered.empty? && orphans.empty? && stale.empty?
        end
      end

      # @param store [LockfileStore] the file: the lock on disk, read and written
      # @param pin_service [PinService] reads a pin against a declaration,
      #   under the integrations' schemes
      # @param resolver [Resolver] chooses each declaration's version in
      #   its universe, with what its integration needs
      # @param lockers [Hash{Symbol => Locker}] integration → the tool that
      #   solves its whole set before the resolution reads it
      # @param integrations [Hash{Symbol => Integration}] integration → its
      #   instance: installs the interpreter pins, and has its say in the
      #   lock (Integration#lock)
      # @param kinds [Hash{Symbol => IntegrationKind}] integration → what
      #   its pins are (Registry.kinds): the interpreters install first
      # @param carried_workflows [CarriedWorkflows] renders the workflow
      #   files the carrying rows bring in, once the lock is written
      # @param ui [Dev::Ui] what the interpreter install says its work
      #   through, and where a refresh that failed is noted
      sig do
        params(
          store: LockfileStore,
          pin_service: PinService,
          resolver: Resolver,
          lockers: T::Hash[Symbol, Locker],
          integrations: T::Hash[Symbol, Integration],
          kinds: T::Hash[Symbol, IntegrationKind],
          carried_workflows: CarriedWorkflows,
          ui: Dev::Ui,
        ).void
      end
      def initialize(store:, pin_service:, resolver:, lockers:, integrations:, kinds:, carried_workflows:, ui:)
        @store = store
        @pin_service = pin_service
        @resolver = resolver
        @lockers = lockers
        @integrations = integrations
        @kinds = kinds
        @carried_workflows = carried_workflows
        @ui = ui
      end

      # Lock every declaration: each pin is today's, at the newest version
      # its declaration admits, after the universes read through a local
      # index are brought up to today (brew's). A refresh that fails —
      # offline, a prefix this user cannot write — is noted, and the
      # resolution reads the index as it is.
      #
      # @param declarations [Array<ScopedDeclaration>] the manifest's
      # @return [Outcome]
      sig { params(declarations: T::Array[ScopedDeclaration]).returns(Outcome) }
      def lock_all(declarations)
        begin
          @resolver.refresh!(declarations)
        rescue Repository::RefreshError => e
          @ui.note("warning: #{e.message} — resolving against the index as it is")
        end
        lock(declarations, within: declarations)
      end

      # Lock the declarations given, among the manifest's: their pins and
      # the pins of what their integrations need are today's; every other
      # pin the manifest asks for stays as the lock has it; a pin nothing
      # asks for is dropped.
      #
      # @param declarations [Array<ScopedDeclaration>] the declarations to
      #   move, each one of `within`
      # @param within [Array<ScopedDeclaration>] the manifest's declarations
      # @return [Outcome]
      # @raise [StandardError] a repository's failure, a locker's, an
      #   interpreter install's: the lock is not written
      # @raise [CarriedWorkflows::CarriesNoTreeError] a carrying row whose
      #   integration places no tree: the lock is written, nothing rendered
      # @raise [CarriedWorkflows::NoWorkflowsCarriedError] a carrying row
      #   whose package ships no workflows/: the lock is written
      sig { params(declarations: T::Array[ScopedDeclaration], within: T::Array[ScopedDeclaration]).returns(Outcome) }
      def lock(declarations, within:)
        previous = @store.read
        interpreters = install_interpreters(declarations, within:, previous:)
        run_lockers(declarations, within:, lockfile: Lockfile.new(merge(previous, interpreters)))

        resolved = @resolver.resolve(declarations)
        moved = declarations.map(&:id)
        today = resolved.map(&:id)
        merged = merge(previous, resolved)
        lockfile = Lockfile.new(merged.select { |pin| asked?(pin, within) && !stale_admission?(pin, moved, today) })
        lockfile = @integrations.values.uniq.reduce(lockfile) { |lock, integration| integration.lock(lock) }
        @store.write(lockfile)
        # Every carrying row, not only the moved ones: a copy behind the
        # render is brought up whichever row this update moved.
        @carried_workflows.render(within, lockfile)
        Outcome.new(lockfile:, previous:)
      end

      # Read the lock against the manifest: which of its declarations no
      # pin answers (PinService), which pins no declaration asks for, and
      # which of the lockers' own files a lock would write differently
      # (Locker#stale — each asked over its integration's declarations,
      # none or not: a gem target's gemspec is checked whether or not the
      # manifest holds a gem row). A pin an integration's manifest needs
      # is asked for by any declaration of that integration. A project
      # never locked has every declaration unanswered.
      #
      # @param declarations [Array<ScopedDeclaration>] the manifest's
      # @return [Drift]
      sig { params(declarations: T::Array[ScopedDeclaration]).returns(Drift) }
      def drift(declarations)
        lockfile = @store.read
        asks = declarations.each_with_object({}) { |decl, acc| acc[decl.id] ||= decl }

        Drift.new(
          locked: @store.exists?,
          unanswered: asks.values.reject do |decl|
            pin = lockfile.pin(decl.id)
            pin && @pin_service.satisfies?(pin, decl)
          end,
          orphans: lockfile.pins.reject { |pin| asked?(pin, declarations) },
          stale: @lockers.flat_map { |integration, locker| locker.stale(declarations.select { |decl| decl.integration == integration }) },
        )
      end

      private

      # The interpreter pins the lock will carry, installed: the ones among
      # the declarations resolve to today's, the rest are the lock's. Each
      # batch installs through its integration, in a frame of its own, as
      # the Installer would open for it.
      #
      # @param declarations [Array<ScopedDeclaration>] the declarations to move
      # @param within [Array<ScopedDeclaration>] the manifest's declarations
      # @param previous [Lockfile] the lock on disk
      # @return [Array<Dependency>] the interpreter pins, installed
      sig do
        params(declarations: T::Array[ScopedDeclaration], within: T::Array[ScopedDeclaration], previous: Lockfile)
          .returns(T::Array[Dependency])
      end
      def install_interpreters(declarations, within:, previous:)
        named = declarations.select { |decl| interpreter?(decl.integration) }
        resolved = named.empty? ? [] : @resolver.resolve(named)
        pins = merge(previous, resolved).select { |pin| interpreter?(pin.integration) && asked?(pin, within) }

        pins.group_by { |pin| @integrations.fetch(pin.integration) }.each do |integration, batch|
          keys = batch.map(&:integration).uniq.join("+")
          @ui.frame("#{keys}: #{batch.size} #{batch.size == 1 ? "pin" : "pins"}") { integration.install_all(batch) }
        end
        pins
      end

      # Each integration's locker over the manifest's declarations of its
      # type, told which of them float.
      #
      # @param declarations [Array<ScopedDeclaration>] the declarations to move
      # @param within [Array<ScopedDeclaration>] the manifest's declarations
      # @param lockfile [Lockfile] the lock as it stands, interpreters pinned
      # @return [void]
      sig { params(declarations: T::Array[ScopedDeclaration], within: T::Array[ScopedDeclaration], lockfile: Lockfile).void }
      def run_lockers(declarations, within:, lockfile:)
        within.group_by(&:integration).each do |integration, typed|
          floating = declarations.select { |decl| decl.integration == integration }.map(&:name).uniq
          @lockers[integration]&.lock(typed, floating:, lockfile:)
        end
      end

      # The lock's pins with the resolved ones merged in: a resolved pin
      # replaces the lock's of the same identity, in place, and keeps the
      # lock's provenance when nothing else about it changed; a pin the
      # lock did not have is appended.
      #
      # @param previous [Lockfile] the lock on disk
      # @param resolved [Array<Dependency>] today's pins
      # @return [Array<Dependency>]
      sig { params(previous: Lockfile, resolved: T::Array[Dependency]).returns(T::Array[Dependency]) }
      def merge(previous, resolved)
        today = resolved.to_h { |pin| [pin.id, pin] }
        kept = previous.pins.map do |prior|
          pin = today.delete(prior.id)
          next prior if pin.nil?

          facts(pin) == facts(prior) ? with_provenance(pin, prior) : pin
        end
        kept + today.values
      end

      # @param integration [Symbol]
      # @return [Boolean] whether the integration's pins are interpreters
      #   the lockers run under
      sig { params(integration: Symbol).returns(T::Boolean) }
      def interpreter?(integration)
        case kind = @kinds.fetch(integration, IntegrationKind::DEFAULT)
        when IntegrationKind::Interpreter then true
        when IntegrationKind::UnderInterpreter, IntegrationKind::Image, IntegrationKind::Package then false
        else T.absurd(kind)
        end
      end

      # Whether the declarations ask for a pin: one of them is the pin's,
      # or one of them stands behind one of its admissions.
      #
      # @param pin [Dependency]
      # @param declarations [Array<ScopedDeclaration>]
      # @return [Boolean]
      sig { params(pin: Dependency, declarations: T::Array[ScopedDeclaration]).returns(T::Boolean) }
      def asked?(pin, declarations)
        declarations.any? { |decl| decl.id == pin.id } ||
          pin.admissions.any? { |admission| admitted?(admission, declarations) }
      end

      # Whether the declarations stand behind an admission: for a need,
      # one of them is of the needing integration; for an edge, one of
      # them is the admitting package.
      #
      # @param admission [Admission]
      # @param declarations [Array<ScopedDeclaration>]
      # @return [Boolean]
      sig { params(admission: Admission, declarations: T::Array[ScopedDeclaration]).returns(T::Boolean) }
      def admitted?(admission, declarations)
        case admission
        when Admission::ByNeed then declarations.any? { |decl| decl.integration == admission.integration }
        when Admission::ByEdge then declarations.any? { |decl| decl.id == admission.admitter }
        else T.absurd(admission)
        end
      end

      # Whether a lock's pin is admitted only through rows this lock moved
      # and today's resolution of them no longer names: its admitters were
      # all re-resolved, and none admitted it again.
      #
      # @param pin [Dependency] a pin of the merge
      # @param moved [Array<PackageId>] the rows this lock re-resolved
      # @param today [Array<PackageId>] the pins their resolution produced
      # @return [Boolean]
      sig { params(pin: Dependency, moved: T::Array[PackageId], today: T::Array[PackageId]).returns(T::Boolean) }
      def stale_admission?(pin, moved, today)
        admitters = admitters(pin)
        return false if admitters.empty? || today.include?(pin.id)

        (admitters - moved).empty?
      end

      # @param pin [Dependency]
      # @return [Array<PackageId>] the packages whose declared edges admitted the pin
      sig { params(pin: Dependency).returns(T::Array[PackageId]) }
      def admitters(pin)
        pin.admissions.grep(Admission::ByEdge).map(&:admitter)
      end

      # The resolution's pin with the lock's provenance, where the lock has
      # any: its source, and its provenance metadata.
      #
      # @param pin [Dependency] the resolved pin
      # @param prior [Dependency] the lock's pin, whose facts are pin's
      # @return [Dependency]
      sig { params(pin: Dependency, prior: Dependency).returns(Dependency) }
      def with_provenance(pin, prior)
        pin.with(
          source: prior.source || pin.source,
          metadata: pin.metadata.merge(prior.metadata.slice(*PROVENANCE_KEYS)),
        )
      end

      # Everything the lock says about a pin but where it came from and
      # what admitted it.
      #
      # @param pin [Dependency]
      # @return [Array] the pin's fact tuple
      sig { params(pin: Dependency).returns(T::Array[T.untyped]) }
      def facts(pin)
        [pin.version, pin.hash, pin.group, pin.metadata.except(*PROVENANCE_KEYS)]
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/ui"
require_relative "activation_check"
require_relative "admission"
require_relative "dependency"
require_relative "environment"
require_relative "integration"
require_relative "lockfile"
require_relative "selection"

module Dev
  module Deps
    # Installs a lock: dispatches its pins to their integrations.
    #
    # Cross-cutting install concerns (install ordering, failure isolation,
    # when the activation is proven) live here, not in Integration or
    # Lockfile. So does the shape of the report: one Ui frame per batch
    # dispatched, titled by the lock keys it spans, inside which the
    # integration speaks; a type with no selected pins has no batch, and so
    # says nothing.
    class Installer
      extend T::Sig

      # The install order has a cycle: some integration's needs are, directly
      # or through other integrations, pins of its own batch, so no batch
      # can go first. Refused rather than guessed — an integration's needs
      # must be pins of other integrations.
      class DependencyCycleError < StandardError; end

      # Aggregate of every failure across the install run, raised after all
      # integrations were attempted — or, when a batch's interpreter
      # resolves wrong on the activated PATH, after that batch (#install).
      # Entries follow install order (prerequisites first), so root causes
      # appear before derivative failures. Raising keeps the caller contract
      # unchanged: a failed run exits non-zero and never writes the
      # installed stamp.
      class InstallFailedError < StandardError
        extend T::Sig

        # @return [Array<String>] one human-readable line per failure
        sig { returns(T::Array[String]) }
        attr_reader :entries

        # @param entries [Array<String>]
        sig { params(entries: T::Array[String]).void }
        def initialize(entries)
          @entries = entries
          super("#{entries.size} dependency install failure(s) — " \
            "installs are idempotent, fix the causes and rerun:\n" \
            "#{entries.map { |entry| "  #{entry}" }.join("\n")}")
        end
      end

      # @param lockfile [Lockfile] the lock to install
      # @param integrations [Hash{Symbol => Integration}] integration type → integration
      # @param ui [Ui] where each batch's frame opens
      # @param activation_check [ActivationCheck] proves the interpreter pins
      #   an install covered resolve, on the activated PATH, to their versions
      sig { params(lockfile: Lockfile, integrations: T::Hash[Symbol, T.untyped], ui: Ui, activation_check: ActivationCheck).void }
      def initialize(lockfile:, integrations:, ui:, activation_check:)
        @lockfile = lockfile
        @integrations = integrations
        @ui = ui
        @activation_check = activation_check
      end

      # Dispatch the lock's pins to their integrations, in the order the
      # lock's graph dictates, proving each batch's interpreters as it goes.
      #
      # Install order is a topological sort over integration batches. The
      # edges are the lock's own: a pin recorded as `needed_by` an
      # integration (the tooling dev's own lock pins for it — xcodes for
      # xcode, wwise-cli for wwise) installs before that integration's
      # batch; and the host prerequisite (brew, through which every such tool
      # arrives) installs before everything. Groups play no part: they are
      # purpose, selected by --group/--except, and nothing installs first
      # because of its group name. A cycle is refused.
      #
      # Selection (the machine's env and host, the operator's Selection) is
      # the lock's (Lockfile#installable). Filtering happens here — at
      # install, never at resolve — so the lock stays the single source of
      # truth for every environment, host and install site.
      #
      # Right after a batch, the interpreter pins among its own are probed
      # through the activation it wrote (ActivationCheck): the batches that
      # follow run under them — bundler under the Ruby, pip under the Python
      # — so an interpreter the PATH resolves to another version is refused
      # there, ahead of what would fail under it in bundler's words, and
      # before a gem home is built on the wrong Ruby. Once every batch ran,
      # the whole selection is probed once more: a batch after an
      # interpreter's may write an activation of its own (a gh asset's bin)
      # that lands ahead of the pin's.
      #
      # @param env [String, nil] environment name for filtering (nil = no filtering)
      # @param environment [Environment, nil] where this install runs; keeps
      #   the pins held there (nil = no filtering)
      # @param selection [Selection] the subset asked for (groups, integrations)
      # @return [void]
      # @raise [DependencyCycleError] if the selected pins' needs form a cycle
      # @raise [InstallFailedError] if any integration reported failures —
      #   every integration was still attempted (failure isolation), unless a
      #   batch's interpreter resolved wrong, after which nothing ran
      # @raise [ActivationCheck::InterpreterMismatchError] everything
      #   installed, yet the activated PATH resolves an interpreter pin to
      #   another version, or to nothing
      sig { params(env: T.nilable(String), environment: T.nilable(Environment), selection: Selection).void }
      def install(env: nil, environment: nil, selection: Selection::ALL)
        selected = @lockfile.installable(env:, environment:, selection:)

        failures = T.let([], T::Array[String])
        ordered_batches(selected).each do |integration, deps|
          failures.concat(dispatch(integration, deps))
          mismatches = probe(deps)
          failures.concat(mismatches)
          # Unlike a batch's failure, isolated so the rest still attempt, a
          # wrong interpreter is not derivative for the batches after it:
          # they would succeed, against the wrong one.
          break if mismatches.any?
        end
        raise InstallFailedError, failures if failures.any?

        @activation_check.check!(selected)
      end

      private

      # Probe one batch's interpreter pins through the activation the batch
      # wrote, as the aggregate reads a batch's failure: labelled by the
      # batch, after the batch's own entries — a Ruby that never installed
      # reads as the install failure it was, then as the missing activation.
      #
      # @param deps [Array<Dependency>] the batch just dispatched
      # @return [Array<String>] one entry when an interpreter among the
      #   batch's pins resolves to another version, or to nothing; else none
      sig { params(deps: T::Array[Dependency]).returns(T::Array[String]) }
      def probe(deps)
        @activation_check.check!(deps)
        []
      rescue ActivationCheck::InterpreterMismatchError => e
        ["#{label(deps)}: #{e.message}"]
      end

      # The selected pins batched per integration INSTANCE, in install order.
      #
      # Batching is by instance rather than by type symbol: types that
      # install through a shared instance (Registry install_alias — e.g. :url
      # deps through :cmake's pipeline) must arrive in one install_all call,
      # or an integration generating batch artifacts (deps.cmake) would
      # overwrite its own output with each partial group. Pins of a type no
      # integration is wired for are dropped. Order is {order}'s.
      #
      # @param deps [Array<Dependency>] the selected pins, in lock order
      # @return [Array<[Integration, Array<Dependency>]>] batches in install order
      # @raise [DependencyCycleError] if the batches' needs form a cycle
      sig { params(deps: T::Array[Dependency]).returns(T::Array[[Integration, T::Array[Dependency]]]) }
      def ordered_batches(deps)
        batches = T.let({}, T::Hash[Integration, T::Array[Dependency]])
        deps.each do |dep|
          integration = @integrations[dep.integration]
          next unless integration

          (batches[integration] ||= []) << dep
        end

        order(batches).map { |integration| [integration, batches.fetch(integration)] }
      end

      # Topological order over the batches' instances. Edges run from the
      # batch that must install first to the one that needs it: the host
      # prerequisite's to every other batch, and a pin's batch to each
      # integration the lock records under its `needed_by` — when that
      # integration has a batch in this install (a need whose user is not
      # selected is still installed, it just orders nothing). Ties keep lock
      # order, so the result is stable run to run.
      #
      # @param batches [Hash{Integration => Array<Dependency>}] in lock order
      # @return [Array<Integration>] the instances, first-to-install first
      # @raise [DependencyCycleError] if the edges form a cycle
      sig { params(batches: T::Hash[Integration, T::Array[Dependency]]).returns(T::Array[Integration]) }
      def order(batches)
        before = T.let({}, T::Hash[Integration, T::Array[Integration]])
        prerequisites, others = batches.keys.partition { |integration| integration.class.host_prerequisite? }
        prerequisites.each { |prerequisite| others.each { |other| (before[other] ||= []) << prerequisite } }
        batches.each do |integration, deps|
          deps.each do |dep|
            dep.admissions.grep(Admission::ByNeed).each do |need|
              needing = @integrations[need.integration]
              (before[needing] ||= []) << integration if needing && batches.key?(needing)
            end
          end
        end

        remaining = batches.keys
        ordered = T.let([], T::Array[Integration])
        until remaining.empty?
          ready = remaining.find { |integration| (before.fetch(integration, []) - ordered).empty? }
          raise DependencyCycleError, cycle_message(remaining.map { |stuck| batches.fetch(stuck) }) if ready.nil?

          ordered << ready
          remaining.delete(ready)
        end
        ordered
      end

      # @param stuck [Array<Array<Dependency>>] the batches no order could place
      # @return [String]
      sig { params(stuck: T::Array[T::Array[Dependency]]).returns(String) }
      def cycle_message(stuck)
        "install order has a cycle among #{stuck.map { |deps| label(deps) }.join(", ")} — " \
          "an integration's needs must be pins of other integrations"
      end

      # Hand one batch to its integration, in a frame of its own.
      #
      # A failing integration never blocks the others: the graph only orders
      # the attempts, so a batch whose prerequisite failed still runs and
      # reports its own, derivative failure after the root cause. Failures
      # are collected — per-dep entries when the integration isolated them
      # (PartialInstallError), one entry when it failed whole (e.g. a tap
      # registration preamble) — and reported by the caller's aggregate. The
      # raise crosses the frame, so the frame closes as a failure; the
      # reasons are the aggregate's to say, once, after every batch ran.
      #
      # @param integration [Integration] the batch's instance
      # @param deps [Array<Dependency>] its pins
      # @return [Array<String>] one entry per failure
      sig { params(integration: Integration, deps: T::Array[Dependency]).returns(T::Array[String]) }
      def dispatch(integration, deps)
        @ui.frame(frame_title(deps)) { integration.install_all(deps) }
        []
      rescue Integration::PartialInstallError => e
        e.failures.map { |name, error| "#{label(deps)}: #{name} — #{error.message}" }
      rescue StandardError => e
        ["#{label(deps)}: #{e.message}"]
      end

      # The batch's frame title: its lock keys and how many pins it carries
      # ("brew+ruby+python: 3 pins").
      #
      # @param deps [Array<Dependency>] one batch
      # @return [String]
      sig { params(deps: T::Array[Dependency]).returns(String) }
      def frame_title(deps)
        "#{label(deps)}: #{deps.size} #{deps.size == 1 ? "pin" : "pins"}"
      end

      # The lock keys a batch spans, joined ("cmake+url").
      #
      # @param deps [Array<Dependency>] one batch
      # @return [String]
      sig { params(deps: T::Array[Dependency]).returns(String) }
      def label(deps)
        deps.map(&:integration).uniq.join("+")
      end
    end
  end
end

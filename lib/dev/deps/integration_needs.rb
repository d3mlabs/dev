# typed: strict
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"
require_relative "dependency"
require_relative "integration"
require_relative "lockfile_store"

module Dev
  module Deps
    # Builds the needs table the Resolver walks — integration symbol → the
    # pins of its tooling — from dev's own deps.lock (dev#911).
    #
    # An integration that shells to a tool (xcode to the xcodes CLI, wwise
    # to wwise-cli) is, in the model, a library dev happens to carry: its
    # tooling is declared in dev's dependencies.rb under the group the
    # integration names (Integration.tooling_group), owned by a target of
    # dev's dev.yml, and pinned by dev's `dev deps update`. The installed
    # dev ships that lock, so the version every adopter receives is the
    # one dev locked — the export rule of a library's recipe target, with
    # the install as the carrier instead of a release. A project's resolve
    # mints each need from the carried pin rather than asking the tool's
    # universe, so `dev deps update` in a project moves a need only when
    # the installed dev's lock moved it.
    #
    # The one check with teeth is that an integration may not need a pin
    # of its own type: the installer orders integration batches by the
    # needs graph, and such a need would be a self-edge it could only
    # refuse. A dev without a lock beside it — a dev-core installed before
    # one shipped — needs nothing: the integration's own refusal names the
    # missing tool at install.
    class IntegrationNeeds
      extend T::Sig

      # An integration's tooling group holds a pin of the integration's own type.
      class SelfNeedError < StandardError; end

      # Where the running dev's own lock sits: its root — the checkout, or
      # the installed dev-core tree, which ships dependencies.rb and
      # deps.lock for this read. Spelled from this file rather than through
      # Dev::DEV_ROOT: the deps layer loads before dev's entry point does.
      DEV_LOCK_DIR = T.let(Pathname(File.expand_path("../../..", __dir__)), Pathname)

      # @param lock_store [LockfileStore] where dev's own lock is read from;
      #   the installed dev's root by default
      sig { params(lock_store: LockfileStore).void }
      def initialize(lock_store: LockfileStore.new(dir: DEV_LOCK_DIR))
        @lock_store = lock_store
      end

      # The needs table for these integrations. Integrations declaring no
      # tooling group are absent: they need no tooling of their own.
      #
      # @param integrations [Hash{Symbol => Class}] integration symbol → the
      #   Integration class that installs it
      # @return [Hash{Symbol => Array<Dependency>}] symbol → the pins of its
      #   tooling group, as dev's lock carries them
      # @raise [SelfNeedError] if a group holds a pin of the integration's own type
      sig do
        params(
          integrations: T::Hash[Symbol, T.class_of(Integration)],
        ).returns(T::Hash[Symbol, T::Array[Dependency]])
      end
      def table(integrations)
        pins = @lock_store.exists? ? @lock_store.read.pins : []
        integrations.each_with_object({}) do |(symbol, klass), table|
          group = klass.tooling_group
          next unless group

          table[symbol] = needs_of(pins, group, symbol)
        end
      end

      private

      # @param pins [Array<Dependency>] dev's lock
      # @param group [Symbol] the integration's tooling group
      # @param symbol [Symbol] the integration the group belongs to
      # @return [Array<Dependency>] the group's pins
      # @raise [SelfNeedError] if any is of the integration's own type
      sig { params(pins: T::Array[Dependency], group: Symbol, symbol: Symbol).returns(T::Array[Dependency]) }
      def needs_of(pins, group, symbol)
        needs = pins.select { |pin| pin.group == group }
        self_needs = needs.select { |need| need.integration == symbol }
        if self_needs.any?
          raise SelfNeedError,
            "dev's lock group #{group.inspect} pins #{self_needs.map(&:name).join(", ")} of its own integration (#{symbol}) — " \
              "an integration's needs are pins of other integrations, installed before it"
        end

        needs
      end
    end
  end
end

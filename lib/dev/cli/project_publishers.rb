# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/dependency"
require "dev/deps/lockfile_service"
require "dev/deps/registry"
require "dev/deps/tap"
require "dev/lifecycle"
require "dev/ui"

module Dev
  module Cli
    # The publishers the project reaches: the write side of every
    # integration the lock reaches, by the `deploy` channel each
    # contributes — `steam` for a project pinning the Steamworks SDK,
    # `ficsit` for one pinning SML, `brew` for one whose Ruby installs
    # through brew — and the one reached by declaration, `gh`, for a
    # project whose dev.yml names it. The lock is the declaration for the
    # first kind, as it is for the images (ProjectImages): a store is
    # publishable exactly when the project already depends on it, because
    # the store *is* that integration, both directions. The `gh` channel's
    # store is the project's own releases, which no pin names, so the
    # channel line in dev.yml is its declaration (Deps::Registry::Reach).
    # Either way a `deploy` child of a contributed channel's name
    # configures it (ChannelBinder).
    #
    # Reads deps.lock once, on first use; the Registry decides which entries
    # the pins reach. The lock also says which **taps** the project pins
    # formulae from (each brew-family pin's `tap:`) — the brew publisher's
    # destination, handed to the Registry's context beside the
    # root so the lock stays the one declaration.
    class ProjectPublishers
      extend T::Sig

      # The lock's key for the tap a brew-family pin comes from (absent for
      # a core formula).
      TAP_KEY = "tap"

      # @param root [Pathname] the checkout (its deps.lock is read, once)
      # @param ui [Dev::Ui] the terminal a publisher onboards a first-time
      #   credential at
      # @param declared [Array<String>] the channel names dev.yml declares
      #   under `deploy:` — what reaches a declaration-reached publisher
      # @param entries [Array<Deps::Registry::Entry>] the registry table to
      #   read the write sides from (tests substitute one)
      sig { params(root: Pathname, ui: Dev::Ui, declared: T::Array[String], entries: T::Array[Deps::Registry::Entry]).void }
      def initialize(root:, ui:, declared:, entries: Deps::Registry::INTEGRATIONS)
        @root = root
        @ui = ui
        @declared = declared
        @entries = entries
        @contributed = T.let(nil, T.nilable(T::Hash[String, Lifecycle::Publisher]))
      end

      # The contributed publishers by channel name, in registry order.
      #
      # @return [Hash{String => Lifecycle::Publisher}]
      # @raise [Deps::LockfileService::RetiredBuildLockError] the checkout still carries build-deps.lock
      sig { returns(T::Hash[String, Lifecycle::Publisher]) }
      def contributed
        @contributed ||= begin
          pins = Deps::LockfileService.new(dir: @root).read.pins
          Deps::Registry.publishers(
            project_root: @root, pinned: pinned_types(pins), declared: @declared, taps: pinned_taps(pins), ui: @ui, entries: @entries,
          )
        end
      end

      # What this dev could contribute by a pin: each channel the table
      # ships to that way, with the types a pin of which reaches it
      # (Registry.publisher_reach) — the lock plays no part. The
      # ChannelBinder's diagnosis of a declared channel the lock leaves
      # protocol-less.
      #
      # @return [Hash{String => Array<Symbol>}]
      sig { returns(T::Hash[String, T::Array[Symbol]]) }
      def reach
        Deps::Registry.publisher_reach(entries: @entries)
      end

      private

      # The integration types the lock pins, each once.
      #
      # @param pins [Array<Deps::Dependency>]
      # @return [Array<Symbol>]
      sig { params(pins: T::Array[Deps::Dependency]).returns(T::Array[Symbol]) }
      def pinned_types(pins)
        pins.map(&:integration).uniq
      end

      # The taps the lock pins formulae from, each once, in lock order.
      #
      # @param pins [Array<Deps::Dependency>]
      # @return [Array<Deps::Tap>]
      sig { params(pins: T::Array[Deps::Dependency]).returns(T::Array[Deps::Tap]) }
      def pinned_taps(pins)
        pins.filter_map { |pin| pin.metadata[TAP_KEY] }.uniq.map { |name| Deps::Tap.new(name: name.to_s) }
      end
    end
  end
end

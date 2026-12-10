# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/ui"
require_relative "../data_root"
require_relative "artifact_store"
require_relative "dependency"
require_relative "lockfile"
require_relative "repository"

module Dev
  module Deps
    # Lifecycle handler for a dependency type.
    #
    # Accepts a Repository and an ArtifactStore via DI at construction.
    # Receives all dependencies for its type at once via install_all —
    # handles per-dep install plus any batch artifacts (e.g. deps.cmake).
    #
    # An integration that shells to a tool of its own names the group of
    # dev's own dependencies.rb that declares it ({.tooling_group}); dev's
    # deps.lock pins it, the installed dev carries the pin beside its tree
    # (IntegrationNeeds), and a using project receives it as dev locked it
    # — in its lock, marked `needed_by`, installed before this
    # integration's batch.
    #
    # What an install says, it says through its Ui, inside the frame the
    # Installer opens for its batch: a step for a child handed the terminal
    # (an installer that may prompt, sudo), a spin for a captured call it
    # parses, a note for a fact with its glyph. An integration with nothing
    # to report says nothing; none writes to stdout directly.
    class Integration
      extend T::Sig

      # The data-root prefix every tree base starts with; the store re-roots it.
      TREES_ROOT = Dev::DataRoot::HOME_ROOT

      # The manifest file name, the same one a project uses.
      MANIFEST_FILE = "dependencies.rb"

      # Aggregate of per-dep failures within one install_all call: the loop
      # attempts every dep (one bad formula must not block an unrelated
      # engine download), collects what failed, and raises this at the end
      # so the run still fails loudly. The Installer flattens the failures
      # into its cross-integration report.
      class PartialInstallError < StandardError
        extend T::Sig

        # @return [Array<[String, StandardError]>] failed dep name → its error
        sig { returns(T::Array[[String, StandardError]]) }
        attr_reader :failures

        # @param failures [Array<[String, StandardError]>]
        sig { params(failures: T::Array[[String, StandardError]]).void }
        def initialize(failures)
          @failures = failures
          lines = failures.map { |name, error| "  #{name}: #{error.message}" }
          super("#{failures.size} dep install(s) failed:\n#{lines.join("\n")}")
        end
      end

      # @param repository [Repository, nil] source adapter for this integration type
      # @param store      [ArtifactStore, nil] where installed trees and downloaded blobs live
      # @param ui         [Ui] what the install says, and where a child that
      #   owns the terminal is announced (the plain tier when nothing listens)
      sig { params(repository: T.nilable(Repository), store: T.nilable(ArtifactStore), ui: Ui).void }
      def initialize(repository:, store:, ui:)
        @repository = repository
        @store = store
        @ui = ui
      end

      class << self
        extend T::Sig

        # Where a tree integration's dependency lives in the store, composed
        # from the integration's placement rule: `<data root>/<integration>/
        # <identity>` as the base, the locked version (gh tag, steam buildid,
        # sdk version) as the version, the integration's marker as the marker.
        # The base is a `~/.dev`-rooted string that the store re-roots onto
        # its own data root; the identity comes from the lock, never from the
        # manifest, so two projects naming the same release differently share
        # one tree and two projects naming different releases alike do not
        # collide. Distinct locked versions coexist beside each other, so
        # switching branches never reinstalls and concurrent jobs on different
        # versions never collide.
        #
        # Tree integrations (gh, steam, wwise) override this; the rest have
        # no tree and say so.
        #
        # @param dep [Dependency] a locked dependency of this integration
        # @return [TreeKey]
        # @raise [NotImplementedError] for an integration that installs no tree
        sig { overridable.params(dep: Dependency).returns(TreeKey) }
        def tree_key(dep)
          raise NotImplementedError, "#{self} installs no tree"
        end

        # The group of dev's own dependencies.rb holding the tooling this
        # integration shells to (`:xcode` for the xcodes CLI), owned there
        # by the `<symbol>-integration` target of dev's dev.yml; nil for an
        # integration that needs no tooling of its own.
        #
        # @return [Symbol, nil]
        sig { overridable.returns(T.nilable(Symbol)) }
        def tooling_group
          nil
        end

        # Whether this integration's pins are the host's prerequisite layer,
        # installed before every other integration's batch. False for all but
        # the host's package manager: the tools other integrations shell to
        # arrive through it.
        #
        # @return [Boolean]
        sig { overridable.returns(T::Boolean) }
        def host_prerequisite?
          false
        end

        # Whether this integration installs its pins on a build host. False
        # for one whose pins another layer consumes from the lock (an
        # image: the container layer builds or pulls it), which has a say
        # in the lock ({#lock}) and no install batch.
        #
        # @return [Boolean]
        sig { overridable.returns(T::Boolean) }
        def installs?
          true
        end
      end

      # The integration's say in the lock being written: the lock with
      # whatever its pins must carry that the resolution does not produce.
      # Most integrations have none, and return the lock as given.
      #
      # @param lockfile [Lockfile] the lock about to be written
      # @return [Lockfile] the lock to write
      sig { overridable.params(lockfile: Lockfile).returns(Lockfile) }
      def lock(lockfile)
        lockfile
      end

      # Install all dependencies of this integration type.
      #
      # @param dependencies [Array<Dependency>] all deps for this integration type
      sig { params(dependencies: T::Array[Dependency]).void }
      def install_all(dependencies)
        raise NotImplementedError, "#{self.class}#install_all must be implemented"
      end

      private

      # Attempt the block for every dep, isolating failures so one bad dep
      # never blocks the rest of the batch. Callers raise PartialInstallError
      # themselves (after skipping any batch post-processing that requires a
      # fully-successful set).
      #
      # @param dependencies [Array<Dependency>]
      # @yieldparam dep [Dependency] the dep to install
      # @return [Array<[String, StandardError]>] failed dep name → its error
      sig do
        params(
          dependencies: T::Array[Dependency],
          blk: T.proc.params(dep: Dependency).void,
        ).returns(T::Array[[String, StandardError]])
      end
      def collect_failures(dependencies, &blk)
        failures = T.let([], T::Array[[String, StandardError]])
        dependencies.each do |dep|
          blk.call(dep)
        rescue StandardError => e
          failures << [dep.name, e]
        end
        failures
      end

      sig { returns(T.nilable(Repository)) }
      attr_reader :repository

      sig { returns(T.nilable(ArtifactStore)) }
      attr_reader :store

      # The store, for integrations that cannot work without one (the
      # Registry always wires one; a nil store is a test double's choice).
      #
      # @return [ArtifactStore]
      sig { returns(ArtifactStore) }
      def store!
        T.must(@store)
      end

      # Instance-side convenience over {.tree_key}.
      #
      # @param dep [Dependency]
      # @return [TreeKey]
      sig { params(dep: Dependency).returns(TreeKey) }
      def tree_key(dep)
        self.class.tree_key(dep)
      end
    end
  end
end

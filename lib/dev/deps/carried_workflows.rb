# typed: strict
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"
require "dev/ui"
require_relative "../lifecycle/carried_workflow"
require_relative "../lifecycle/shipped_workflow"
require_relative "artifact_store"
require_relative "carry"
require_relative "dependency"
require_relative "integration"
require_relative "lockfile"
require_relative "manifest_error"
require_relative "scoped_declaration"
require_relative "tree_integrations"

module Dev
  module Deps
    # The workflow files the manifest's carrying rows bring into the
    # project, rendered beside the lock (plans#131, dev#1318).
    #
    # A package that runs a process in its adopters ships the process's
    # workflow callers under `workflows/` in its tree (a target's
    # `/workflows` files); a row saying `carries: :workflows` acknowledges
    # running it. Each such file is rendered to `.github/workflows/<file>`
    # as a Lifecycle::CarriedWorkflow — the template under a marker naming
    # the package, the locked version and this command — at every `dev deps
    # update`: a missing copy is created, a marked copy behind the render
    # updated, an unmarked copy is the repo's and left alone. The render is
    # a copy of the template, never an edit for a repo-specific fact.
    #
    # The template is the package's tree in the store at the locked
    # version: a lock is metadata-only, so a tree the store does not hold
    # yet is installed through the pin's integration first, as the
    # interpreters are. The carry is the direct row's: a transitive pin
    # has no row and renders nothing.
    class CarriedWorkflows
      extend T::Sig

      # Where a package's tree holds the files its adopters carry.
      WORKFLOWS_SUBDIR = "workflows"
      # The command a rendered copy's marker names to refresh it.
      REFRESH = "dev deps update"

      # A carrying row whose integration places no tree in the store: there
      # is no `workflows/` to read, whatever the package ships.
      class CarriesNoTreeError < ManifestError; end

      # A carrying row whose package's tree, at the locked version, ships
      # no `workflows/` directory: the row acknowledges a process the
      # package does not publish.
      class NoWorkflowsCarriedError < ManifestError; end

      # A pin's tree the store still does not hold after its integration
      # installed it: the install is the integration's, the tree read back
      # is the verdict.
      class TreeNotHeldError < StandardError; end

      # @param project_root [Pathname] the repo root the copies land under
      # @param store [ArtifactStore] where the tree integrations publish trees
      # @param integrations [Hash{Symbol => Integration}] integration → its
      #   instance, installing the tree of a pin the store lacks
      # @param ui [Dev::Ui] what each render says its work through
      sig do
        params(
          project_root: Pathname,
          store: ArtifactStore,
          integrations: T::Hash[Symbol, Integration],
          ui: Dev::Ui,
        ).void
      end
      def initialize(project_root:, store:, integrations:, ui:)
        @project_root = project_root
        @store = store
        @integrations = integrations
        @ui = ui
      end

      # Render every carried workflow of the rows that carry them, at the
      # versions the lock pins. A carrying row the lock does not pin yet
      # (a partial `dev deps update <name>` of another row, before this
      # one's first lock) has no version to render at and renders nothing
      # until its lock comes.
      #
      # @param declarations [Array<ScopedDeclaration>] the manifest's rows
      # @param lockfile [Lockfile] the lock as written
      # @return [void]
      # @raise [CarriesNoTreeError] if a carrying row's integration places no tree
      # @raise [NoWorkflowsCarriedError] if a carrying row's tree ships no workflows/
      # @raise [Integration::PartialInstallError] if a tree the store lacks fails to install
      # @raise [TreeNotHeldError] if the store holds no tree after the install
      sig { params(declarations: T::Array[ScopedDeclaration], lockfile: Lockfile).void }
      def render(declarations, lockfile)
        declarations.select { |decl| decl.carries?(Carry::Workflows) }.uniq(&:id).each do |decl|
          pin = lockfile.pin(decl.id)
          next unless pin

          workflow_files(pin).each do |file|
            carried_workflow(pin, file).converge(ui: @ui, title: "#{pin.name} carries", created: "commit it.", refresh: REFRESH)
          end
        end
      end

      private

      # The files directly under the pin's tree's `workflows/`, sorted.
      #
      # @param pin [Dependency] a carrying row's pin
      # @return [Array<Pathname>]
      # @raise [CarriesNoTreeError]
      # @raise [NoWorkflowsCarriedError]
      sig { params(pin: Dependency).returns(T::Array[Pathname]) }
      def workflow_files(pin)
        workflows = held_tree(pin) / WORKFLOWS_SUBDIR
        unless workflows.directory?
          raise NoWorkflowsCarriedError,
            "#{pin.integration} #{pin.name.inspect} carries: :workflows, and #{pin.name} #{pin.version} ships no " \
              "#{WORKFLOWS_SUBDIR}/ — a package its adopters carry lists /#{WORKFLOWS_SUBDIR} in its target's files:"
        end

        workflows.children.select(&:file?).sort
      end

      # The pin's tree in the store, installed through its integration when
      # the store does not hold it yet.
      #
      # @param pin [Dependency] a carrying row's pin
      # @return [Pathname] the published tree
      # @raise [CarriesNoTreeError]
      # @raise [Integration::PartialInstallError]
      # @raise [TreeNotHeldError]
      sig { params(pin: Dependency).returns(Pathname) }
      def held_tree(pin)
        placed_by = TREE_INTEGRATIONS[pin.integration]
        unless placed_by
          raise CarriesNoTreeError,
            "#{pin.integration} #{pin.name.inspect} carries: :workflows, and a #{pin.integration} row places no tree — " \
              "carries: is for a row whose package ships a tree (#{TREE_INTEGRATIONS.keys.join(", ")})"
        end

        key = placed_by.tree_key(pin)
        held = @store.tree(key)
        return held if held

        @ui.frame("#{pin.integration}: #{pin.name} #{pin.version} (carried)") { @integrations.fetch(pin.integration).install_all([pin]) }
        # The install is the integration's; the tree read back is the verdict.
        @store.tree(key) || raise(TreeNotHeldError,
          "#{pin.integration} #{pin.name} #{pin.version}: installed, and the store holds no tree at #{key.base}/#{key.version}")
      end

      # The repo's copy of one of the pin's workflow files.
      #
      # @param pin [Dependency] the carrying row's pin
      # @param file [Pathname] the file in the pin's tree
      # @return [Lifecycle::CarriedWorkflow]
      sig { params(pin: Dependency, file: Pathname).returns(Lifecycle::CarriedWorkflow) }
      def carried_workflow(pin, file)
        Lifecycle::CarriedWorkflow.new(
          path: @project_root / Lifecycle::ShippedWorkflow::PROJECT_DIR / file.basename,
          template: file.read,
          package: pin.name,
          version: pin.version,
        )
      end
    end
  end
end

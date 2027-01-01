# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "dev/ui"
require_relative "../value_equality"
require_relative "workflow_marker"

module Dev
  module Lifecycle
    # A workflow file a package ships as an adopter's tree carries it
    # (plans#131): the package's template rendered under a WorkflowMarker
    # first line naming the package, the version and the refreshing
    # command, at the path the adopter commits it. The marker says whose
    # the copy is: one carrying it is the package's to refresh, one without
    # it is the repo's own — never written, refused or reported. Human
    # review and merge stay the gate: a write lands in the working tree,
    # the diff is the repo's to commit.
    #
    # One type for every carried caller — dev's own stubs (`dev plan
    # init`, `dev fleet init`, the refusal a dispatching verb gives a
    # drifted copy) and a dependency's, rendered beside the lock.
    class CarriedWorkflow
      extend T::Sig

      # Where the repo's copy stands. Sealed: three states, and a reader
      # cases over them.
      module State
        extend T::Sig
        extend T::Helpers
        include Kernel
        abstract!
        sealed!

        # No copy at the path.
        class Missing
          extend T::Sig
          extend T::Helpers
          include State
          include Dev::ValueEquality::Derived
          final!

          # @return [Array] the members that constitute identity: none
          sig(:final) { override.returns(T::Array[T.anything]) }
          def equality_members
            []
          end
        end

        # A copy whose first line is not the marker: the repo's own.
        class Unmarked
          extend T::Sig
          extend T::Helpers
          include State
          include Dev::ValueEquality::Derived
          final!

          # @return [Array] the members that constitute identity: none
          sig(:final) { override.returns(T::Array[T.anything]) }
          def equality_members
            []
          end
        end

        # A copy carrying the marker: the package's, with what the marker
        # says read out, and whether the copy is the render.
        class Marked
          extend T::Sig
          extend T::Helpers
          include State
          include Dev::ValueEquality::Derived
          final!

          # @return [String] the package the marker names
          sig(:final) { returns(String) }
          attr_reader :package

          # @return [String, nil] the version the marker names; nil for the
          #   legacy line, which named none (WorkflowMarker::LEGACY_PATTERN)
          sig(:final) { returns(T.nilable(String)) }
          attr_reader :version

          # @return [String] the command the marker names to refresh the copy
          sig(:final) { returns(String) }
          attr_reader :refresh

          # @param package [String]
          # @param version [String, nil]
          # @param refresh [String]
          # @param current [Boolean] whether the copy is the render: the
          #   package's and version's, its body the template
          sig(:final) { params(package: String, version: T.nilable(String), refresh: String, current: T::Boolean).void }
          def initialize(package:, version:, refresh:, current:)
            @package = package
            @version = version
            @refresh = refresh
            @current = current
          end

          # @return [Boolean] whether the copy is the render — false for a
          #   copy of another version, an edited body, or the legacy line
          sig(:final) { returns(T::Boolean) }
          def current?
            @current
          end

          # @return [Array] the members that constitute identity
          sig(:final) { override.returns(T::Array[T.anything]) }
          def equality_members
            [@package, @version, @refresh, @current]
          end
        end
      end

      # @return [Pathname] the repo's copy
      sig { returns(Pathname) }
      attr_reader :path

      # @param path [Pathname] the repo's copy
      # @param template [String] the package's file as it ships, without the marker line
      # @param package [String] the package the template is from
      # @param version [String] the package's version the template is at: its lock entry's, or `Dev::VERSION` for dev's own
      sig { params(path: Pathname, template: String, package: String, version: String).void }
      def initialize(path:, template:, package:, version:)
        @path = path
        @template = template
        @package = package
        @version = version
      end

      # The copy as the package renders it: the marker, then the template.
      #
      # @param refresh [String] the command the marker names to refresh the copy
      # @return [String]
      sig { params(refresh: String).returns(String) }
      def render(refresh:)
        "#{WorkflowMarker.new(package: @package, version: @version, refresh:).line}\n#{@template}"
      end

      # Read the copy's first line.
      #
      # @return [State]
      sig { returns(State) }
      def state
        return State::Missing.new unless @path.file?

        first_line, _newline, body = @path.read.partition("\n")
        marker = WorkflowMarker.parse(first_line)
        return marked(marker, body) if marker

        legacy = WorkflowMarker::LEGACY_PATTERN.match(first_line)
        return State::Unmarked.new unless legacy

        # The legacy line: dev's, with no version to read, so never the render.
        State::Marked.new(package: WorkflowMarker::LEGACY_PACKAGE, version: nil, refresh: T.must(legacy[:refresh]), current: false)
      end

      # Write the render at the path, making the directory on the way.
      #
      # @param refresh [String] the command the marker names to refresh the copy
      # @return [void]
      sig { params(refresh: String).void }
      def write(refresh:)
        FileUtils.mkdir_p(@path.dirname)
        @path.write(render(refresh:))
      end

      # Bring the repo's copy to the render as an `init` verb does, and say
      # what happened: a missing copy is created, a marked one behind the
      # render updated (the diff is the repo's to review and commit), a
      # current one left, and an unmarked one never touched. One frame,
      # one line.
      #
      # @param ui [Ui]
      # @param title [String] the frame's title, before the path
      # @param created [String] what the line says to do with a fresh copy
      # @param refresh [String] the command the marker names to refresh the copy: the verb running this
      # @return [void]
      sig { params(ui: Ui, title: String, created: String, refresh: String).void }
      def converge(ui:, title:, created:, refresh:)
        ui.frame("#{title} (#{@path})") do
          copy = state
          case copy
          when State::Missing
            write(refresh:)
            ui.note("{{v}} created #{@path} — #{created}")
          when State::Unmarked
            ui.note("#{@path} is repo-owned (no marker) — left untouched.")
          when State::Marked
            if copy.current?
              ui.note("{{v}} #{@path} is up to date.")
            else
              write(refresh:)
              ui.note("{{v}} updated #{@path} — review with `git diff`, then commit.")
            end
          else
            # simplecov:disable — the module is sealed with no other member; T.absurd keeps the static proof.
            T.absurd(copy)
            # simplecov:enable
          end
        end
      end

      private

      # A marked copy's state. The line's command is advice, not identity:
      # what the copy is, is the package, the version and the body, so a
      # render whose command changed is still the render.
      #
      # @param marker [WorkflowMarker] the copy's first line
      # @param body [String] the copy after its first line
      # @return [State::Marked]
      sig { params(marker: WorkflowMarker, body: String).returns(State::Marked) }
      def marked(marker, body)
        current = marker.package == @package && marker.version == @version && body == @template
        State::Marked.new(package: marker.package, version: marker.version, refresh: marker.refresh, current:)
      end
    end
  end
end

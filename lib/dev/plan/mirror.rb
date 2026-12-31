# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "dev/ui"

module Dev
  module Plan
    # A file dev ships as a repo carries it: `dev plan init` writes dev's
    # render into the repo's working tree (the plan workflow stub under
    # `.github/workflows/`), and the marker in the render says whose the
    # copy is. A copy carrying the marker is dev's to refresh; one without
    # it is the repo's own, never touched. Human review and merge stay the
    # gate: `init` writes the tree, the diff is the repo's to commit.
    class Mirror
      extend T::Sig

      # Where the repo's copy stands against dev's render.
      class State < T::Enum
        enums do
          # No copy at the path.
          Missing = new
          # A copy without the marker: the repo's own.
          RepoOwned = new
          # The render, byte for byte.
          Current = new
          # A marker-carrying copy that is not the render.
          Stale = new
        end
      end

      # @return [Pathname] the repo's copy
      sig { returns(Pathname) }
      attr_reader :path

      # @param path [Pathname] the repo's copy
      # @param rendered [String] what dev ships, as the copy should read
      # @param marker [String] the line whose presence makes the copy dev's
      sig { params(path: Pathname, rendered: String, marker: String).void }
      def initialize(path:, rendered:, marker:)
        @path = path
        @rendered = rendered
        @marker = marker
      end

      # @return [State]
      sig { returns(State) }
      def state
        return State::Missing unless @path.exist?

        content = @path.read
        return State::RepoOwned unless content.include?(@marker)

        content == @rendered ? State::Current : State::Stale
      end

      # Write dev's render at the path, making the directory on the way.
      #
      # @return [void]
      sig { void }
      def write
        FileUtils.mkdir_p(@path.dirname)
        @path.write(@rendered)
      end

      # Bring the repo's copy to dev's render as an `init` verb does, and
      # say what happened: a missing copy is created, a stale one updated
      # (the diff is the repo's to review and commit), a current one left,
      # and a repo-owned one never touched. One frame, one line.
      #
      # @param ui [Ui]
      # @param title [String] the frame's title, before the path
      # @param created [String] what the line says to do with a fresh copy
      # @return [void]
      sig { params(ui: Ui, title: String, created: String).void }
      def converge(ui:, title:, created:)
        ui.frame("#{title} (#{@path})") do
          current = state
          case current
          when State::Missing
            write
            ui.note("{{v}} created #{@path} — #{created}")
          when State::RepoOwned
            ui.note("#{@path} is repo-owned (no dev marker) — left untouched.")
          when State::Current
            ui.note("{{v}} #{@path} is up to date.")
          when State::Stale
            write
            ui.note("{{v}} updated #{@path} — review with `git diff`, then commit.")
          else
            # simplecov:disable — the enum has no other member; T.absurd keeps the static proof.
            T.absurd(current)
            # simplecov:enable
          end
        end
      end
    end
  end
end

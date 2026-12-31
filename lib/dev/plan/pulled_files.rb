# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "workspace"

module Dev
  module Plan
    # The pulled plan files of a checkout, as a board's host watches them
    # (dev#1280; plans#137, *the driver keeps the reach fresh*): whether
    # any plan file under the directory was written, added or removed
    # since the last look — each file's mtime and size, read with one
    # stat apiece — so the host knows the driver's pass refreshed the
    # files and has the presenter derive its model again. The first look
    # answers true when the directory holds any: a board attaching late
    # derives from the files before its first frame. A directory without
    # files, or none at all, never moves — a record whose driver predates
    # the files draws from its stream, and no look says otherwise.
    class PulledFiles
      extend T::Sig

      # One file's mark: where it is, when it was last written, how long it is.
      Mark = T.type_alias { [Pathname, Time, Integer] }

      # @param directory [Pathname] where the pulled plan files are (`.cursor/plans/`)
      sig { params(directory: Pathname).void }
      def initialize(directory:)
        @directory = directory
        @seen = T.let([], T::Array[Mark])
      end

      # @return [Boolean] whether the files differ from the last look's — or the first look finds any
      sig { returns(T::Boolean) }
      def moved?
        now = marks
        return false if now == @seen

        @seen = now
        true
      end

      private

      # @return [Array<Array(Pathname, Time, Integer)>] every plan file's mark, in name order; none without the directory
      sig { returns(T::Array[Mark]) }
      def marks
        return [] unless @directory.directory?

        @directory.glob(Workspace::PLAN_GLOB).sort.filter_map do |path|
          stat = path.stat
          [path, stat.mtime, stat.size]
        rescue Errno::ENOENT
          # Removed between the listing and the stat: the next look reads the directory as it is then.
          nil
        end
      end
    end
  end
end

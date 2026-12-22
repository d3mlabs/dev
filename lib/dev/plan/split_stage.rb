# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "node_draft"

module Dev
  module Plan
    # A plan's staged split: the node drafts `dev plan split --dry` wrote
    # under one directory, read back by the apply. The files are the
    # stage — there is no manifest: a draft's facts are its own lines, the
    # order is the Consumes tokens among them, and an applied draft is
    # removed, so an apply that stops midway resumes from what is left.
    class SplitStage
      extend T::Sig

      # Drafts wait on each other in a cycle: none can be created first.
      class CycleError < RuntimeError; end

      # @return [Pathname] the stage directory
      sig { returns(Pathname) }
      attr_reader :dir

      # @param dir [Pathname]
      sig { params(dir: Pathname).void }
      def initialize(dir:)
        @dir = dir
      end

      # @return [Boolean] whether the stage holds any draft
      sig { returns(T::Boolean) }
      def staged?
        !drafts.empty?
      end

      # @return [Array<NodeDraft>] the drafts, by file name
      # @raise [NodeDraft::MalformedError] when a file is not a draft
      sig { returns(T::Array[NodeDraft]) }
      def drafts
        return [] unless @dir.directory?

        @dir.glob("*#{NodeDraft::FILE_SUFFIX}").sort.map { |path| NodeDraft.new(basename: path.basename.to_s, text: path.read) }
      end

      # Replace the stage with these drafts; none leaves no stage.
      #
      # @param drafts [Array<NodeDraft>]
      # @return [void]
      sig { params(drafts: T::Array[NodeDraft]).void }
      def write(drafts)
        clear
        return if drafts.empty?

        FileUtils.mkdir_p(@dir)
        drafts.each { |draft| (@dir / draft.basename).write(draft.text) }
      end

      # @return [void]
      sig { void }
      def clear
        FileUtils.rm_rf(@dir)
      end

      # Take an applied draft off the stage; the last one takes the directory.
      #
      # @param draft [NodeDraft]
      # @return [void]
      sig { params(draft: NodeDraft).void }
      def remove(draft)
        FileUtils.rm_f(@dir / draft.basename)
        clear unless staged?
      end

      # The order the drafts are created in: a draft after every sibling
      # its Consumes name (Kahn's algorithm, ties by file name).
      #
      # @param drafts [Array<NodeDraft>]
      # @return [Array<NodeDraft>]
      # @raise [NodeDraft::UnresolvedSiblingError] when a Consumes names a draft not in the stage
      # @raise [CycleError]
      sig { params(drafts: T::Array[NodeDraft]).returns(T::Array[NodeDraft]) }
      def order(drafts)
        by_name = drafts.to_h { |draft| [draft.basename, draft] }
        waits = drafts.to_h do |draft|
          missing = draft.consumed_siblings.reject { |basename| by_name.key?(basename) }
          raise NodeDraft::UnresolvedSiblingError, "#{draft.basename} waits on #{missing.join(", ")}, not in the stage" unless missing.empty?

          [draft.basename, draft.consumed_siblings.dup]
        end
        ordered = T.let([], T::Array[NodeDraft])
        until waits.empty?
          ready = waits.keys.select { |name| T.must(waits[name]).empty? }.sort
          raise CycleError, "the drafts wait on each other in a cycle: #{waits.keys.sort.join(", ")}" if ready.empty?

          ready.each do |name|
            ordered << by_name.fetch(name)
            waits.delete(name)
            waits.each_value { |names| names.delete(name) }
          end
        end
        ordered
      end
    end
  end
end

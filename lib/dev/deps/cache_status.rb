# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "pathname"
require "stringio"
require_relative "../aligned_rows"
require_relative "../lifecycle/byte_size"
require_relative "../cache_ttl"
require_relative "../data_root"
require_relative "../disk_usage"
require_relative "artifact_store"
require_relative "tree_retention"

module Dev
  module Deps
    # What the store holds and why each tree stays — the dependencies' half
    # of `dev cache status`, over the same enumeration and the same rule
    # `dev cache gc` removes by, so what status says goes is what gc takes.
    # A pure report, written to its stream: every published tree, base by
    # base, with its verdict; then the tool caches. With a DiskUsage, each
    # row carries its size — the slow part on a large store, so it is
    # asked for.
    class CacheStatus
      extend T::Sig

      # @param store [ArtifactStore]
      # @param retention [TreeRetention] the keep rule, as gc would apply it now
      # @param ttl [Dev::CacheTtl] the TTL the rule reads, named in the heading
      # @param out [IO, StringIO]
      # @param usage [Dev::DiskUsage, nil] sizes, when asked for
      sig { params(store: ArtifactStore, retention: TreeRetention, ttl: Dev::CacheTtl, out: T.any(IO, StringIO), usage: T.nilable(Dev::DiskUsage)).void }
      def initialize(store:, retention:, ttl:, out:, usage: nil)
        @store = store
        @retention = retention
        @ttl = ttl
        @out = out
        @usage = usage
      end

      # @return [void]
      sig { void }
      def report
        report_trees
        report_tool_caches
      end

      private

      # @return [void]
      sig { void }
      def report_trees
        trees = @store.trees.sort_by { |tree| [tree.key.base, tree.version] }
        @out.puts "Trees (ttl #{@ttl})"
        return @out.puts "  none" if trees.empty?

        rows = trees.map { |tree| [label(tree), size_of(tree.path), @retention.verdict(tree).to_s] }
        AlignedRows.print(@out, rows)
      end

      # @return [void]
      sig { void }
      def report_tool_caches
        tools = @store.tool_caches
        return @out.puts "Tool caches: none" if tools.empty?

        sizes = tools.map { |tool| @usage && @usage.size(@store.tool_cache(tool)) }
        total = sizes.all? ? "  #{Lifecycle::ByteSize.new(bytes: T.cast(sizes, T::Array[Integer]).sum).approximate}" : ""
        @out.puts "Tool caches: #{tools.join(", ")}#{total}  (kept unless dev cache gc --tool-caches)"
      end

      # The tree's path under the data root: `gh/d3mlabs/unreal-engine/5.8.0-wine-8`.
      #
      # @param tree [PublishedTree]
      # @return [String]
      sig { params(tree: PublishedTree).returns(String) }
      def label(tree)
        "#{tree.key.base.delete_prefix("#{Dev::DataRoot::HOME_ROOT}/")}/#{tree.version}"
      end

      # @param path [Pathname]
      # @return [String, nil] the size, or nil when not asked or not known
      sig { params(path: Pathname).returns(T.nilable(String)) }
      def size_of(path)
        usage = @usage
        return nil unless usage

        bytes = usage.size(path)
        bytes ? Lifecycle::ByteSize.new(bytes:).approximate : "?"
      end
    end
  end
end

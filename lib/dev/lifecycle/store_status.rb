# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "pathname"
require "stringio"
require "dev/aligned_rows"
require "dev/lifecycle/byte_size"
require "dev/cache_ttl"
require "dev/disk_usage"
require "dev/elapsed_time"
require_relative "git_state"
require_relative "store"

module Dev
  module Lifecycle
    # What one project's artifact store holds and what `dev cache gc` would
    # do with each entry — the lifecycle half of `dev cache status`, by
    # StoreGc's rule: an artifact clean at the checkout's commit is current
    # and kept; one of another commit or a dirty tree goes; a directory no
    # target declares goes; a release download written within the TTL
    # stays. A pure report, written to its stream.
    class StoreStatus
      extend T::Sig

      # @param store [Store]
      # @param out [IO, StringIO]
      # @param usage [Dev::DiskUsage, nil] sizes, when asked for
      sig { params(store: Store, out: T.any(IO, StringIO), usage: T.nilable(Dev::DiskUsage)).void }
      def initialize(store:, out:, usage: nil)
        @store = store
        @out = out
        @usage = usage
      end

      # @param state [GitState] the tree as it is now
      # @param ttl [Dev::CacheTtl]
      # @param now [Time]
      # @return [void]
      # @raise [Store::MisnamedArtifactError]
      # @raise [Manifest::MalformedManifestError]
      sig { params(state: GitState, ttl: Dev::CacheTtl, now: Time).void }
      def report(state:, ttl:, now: Time.now)
        report_artifacts(state)
        report_releases(ttl, now)
      end

      private

      # @param state [GitState]
      # @return [void]
      sig { params(state: GitState).void }
      def report_artifacts(state)
        rows = @store.artifacts.map { |artifact| [artifact.dir.basename.to_s, size_of(artifact.dir), artifact_verdict(artifact, state)] }
        rows += @store.orphans.map { |directory| [directory.basename.to_s, size_of(directory), "no target declares it — next gc removes it"] }
        @out.puts "Artifacts under #{@store.root}"
        return @out.puts "  none" if rows.empty?

        AlignedRows.print(@out, rows.sort_by(&:first))
      end

      # @param artifact [Artifact]
      # @param state [GitState]
      # @return [String]
      sig { params(artifact: Artifact, state: GitState).returns(String) }
      def artifact_verdict(artifact, state)
        return "current at #{state.sha} (#{artifact.manifest.build_id})" if artifact.manifest.clean_at?(state.sha)
        return "#{artifact.manifest.build_id}; no checkout to measure against (kept)" if state.sha.nil?

        "#{artifact.manifest.build_id}; HEAD is #{state.sha} — next gc removes it"
      end

      # @param ttl [Dev::CacheTtl]
      # @param now [Time]
      # @return [void]
      sig { params(ttl: Dev::CacheTtl, now: Time).void }
      def report_releases(ttl, now)
        releases = @store.release_dirs
        @out.puts "Releases under #{@store.releases_dir}"
        return @out.puts "  none" if releases.empty?

        rows = releases.map do |directory|
          written = Dev::ElapsedTime.format(now - directory.mtime)
          verdict = ttl.expired?(directory.mtime, now:) ? "written #{written} ago — next gc removes it" : "written #{written} ago"
          [directory.basename.to_s, size_of(directory), verdict]
        end
        AlignedRows.print(@out, rows)
      end

      # @param path [Pathname]
      # @return [String, nil]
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

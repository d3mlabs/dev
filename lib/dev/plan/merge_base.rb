# typed: strict
# frozen_string_literal: true

require "fileutils"
require_relative "../cache_ttl"

module Dev
  module Plan
    # The remote body of an issue as it was at one sync point, kept under
    # ~/.local/state/ai-flow/<owner>-<repo>-<n>@<synced_at>.md. A linked plan
    # file names its sync point in its header, so the base it reads is the
    # ancestor of its own body and the remote's — two checkouts of one
    # machine holding the same issue at different sync points read two
    # different bases, and a push from one never makes the other read as
    # ahead. The ancestor text is what makes a 3-way merge possible when both
    # sides changed.
    #
    # A write keeps the issue's bases of the last cache TTL: an older sync
    # point's base goes with it, so a file that long unsynced is judged as
    # one with no record — refused when it differs, never overwritten. A
    # base at <owner>-<repo>-<n>.md, without a sync point, is from before
    # sync points were recorded: never read, removed by the first write.
    class MergeBase
      extend T::Sig

      # @param state_dir [String, nil] override for tests; defaults to
      #   $XDG_STATE_HOME/ai-flow (~/.local/state/ai-flow)
      sig { params(state_dir: T.nilable(String)).void }
      def initialize(state_dir: nil)
        @state_dir = T.let(state_dir || default_state_dir, String)
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param synced_at [String] the sync point the local file's header names
      # @return [String, nil] the base body, or nil when no sync recorded
      sig { params(owner_repo: String, number: Integer, synced_at: String).returns(T.nilable(String)) }
      def read(owner_repo, number, synced_at:)
        path = path_for(owner_repo, number, synced_at:)
        File.exist?(path) ? File.read(path) : nil
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param body [String]
      # @param synced_at [String] the sync point the local file's header records
      # @param now [Time] what the issue's other bases are aged against
      # @return [void]
      sig { params(owner_repo: String, number: Integer, body: String, synced_at: String, now: Time).void }
      def write(owner_repo, number, body, synced_at:, now: Time.now)
        FileUtils.mkdir_p(@state_dir)
        path = path_for(owner_repo, number, synced_at:)
        File.write(path, body)
        FileUtils.rm_f(legacy_path_for(owner_repo, number))
        prune(owner_repo, number, keep: path, now:)
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param synced_at [String]
      # @return [String]
      sig { params(owner_repo: String, number: Integer, synced_at: String).returns(String) }
      def path_for(owner_repo, number, synced_at:)
        File.join(@state_dir, "#{owner_repo.tr("/", "-")}-#{number}@#{synced_at.tr(":", "-")}.md")
      end

      private

      # The issue's other bases past the cache TTL, removed.
      #
      # @param owner_repo [String]
      # @param number [Integer]
      # @param keep [String] the base just written
      # @param now [Time]
      # @return [void]
      sig { params(owner_repo: String, number: Integer, keep: String, now: Time).void }
      def prune(owner_repo, number, keep:, now:)
        Dir.glob(File.join(@state_dir, "#{owner_repo.tr("/", "-")}-#{number}@*.md")).each do |path|
          next if path == keep
          next unless Dev::CacheTtl::DEFAULT.expired?(File.mtime(path), now:)

          FileUtils.rm_f(path)
        end
      end

      # @param owner_repo [String]
      # @param number [Integer]
      # @return [String] the one-file-per-issue path from before sync points
      sig { params(owner_repo: String, number: Integer).returns(String) }
      def legacy_path_for(owner_repo, number)
        File.join(@state_dir, "#{owner_repo.tr("/", "-")}-#{number}.md")
      end

      # @return [String]
      sig { returns(String) }
      def default_state_dir
        state_home = ENV.fetch("XDG_STATE_HOME", File.join(Dir.home, ".local", "state"))
        File.join(state_home, "ai-flow")
      end
    end
  end
end

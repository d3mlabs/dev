# typed: strict
# frozen_string_literal: true

require "fileutils"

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
    # A base at <owner>-<repo>-<n>.md, without a sync point, is from before
    # sync points were recorded: read for any sync point, removed by the
    # first write.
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
        return File.read(path) if File.exist?(path)

        legacy = legacy_path_for(owner_repo, number)
        File.exist?(legacy) ? File.read(legacy) : nil
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param body [String]
      # @param synced_at [String] the sync point the local file's header records
      # @return [void]
      sig { params(owner_repo: String, number: Integer, body: String, synced_at: String).void }
      def write(owner_repo, number, body, synced_at:)
        FileUtils.mkdir_p(@state_dir)
        File.write(path_for(owner_repo, number, synced_at:), body)
        FileUtils.rm_f(legacy_path_for(owner_repo, number))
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

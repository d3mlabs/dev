# typed: strict
# frozen_string_literal: true

require "open3"
require "pathname"
require "set"
require_relative "deps/cmake_integration"
require_relative "deps/luarocks_integration"
require_relative "footprint/committed_path"
require_relative "learnings/layout"
require_relative "plan/workspace"
require_relative "project_shadowenv"
require_relative "shadowenv_python"
require_relative "skills/layout"
require_relative "ui"

module Dev
  # What dev materializes into an adopting repo's checkout that must never
  # be committed — and the one mechanism that makes "gitignored" a fact
  # rather than a README claim. Each producer owns the ignore line for the
  # path it materializes (the constant sits beside the path it covers, so
  # the two cannot drift); this module collects them, writes them into the
  # repo's `.gitignore` under one marker block, and checks them. The list
  # is documented, row for row, in docs/gitignore.md.
  #
  # Two kinds of producer: activation state a `dependencies.rb` directive
  # materializes (the per-side lisps and venv links, the cmake source
  # links, the luarocks tree — every one naming a path on one machine), and
  # the agent links the learnings, skills and plan modules place. The list
  # is unconditional: a project that declares no `python` ignores `.venv`
  # for nothing, which costs a line, where a conditional list would cost a
  # second writer per directive.
  #
  # Idempotency is per path, judged by git itself (`git check-ignore`): a
  # path the user already covers with their own pattern is left alone, a
  # missing one is added inside dev's block. Lines the user wrote are never
  # moved or rewritten.
  #
  # The check runs the other way too: the paths dev expects a repo to
  # commit (COMMITTED_PATHS) must not be ignored, or a learning a capture
  # pass writes never reaches its PR. A repo ignoring `.cursor/` wholesale
  # covers the managed paths under it and swallows the committed ones in
  # the same line, so a pass of the first check alone reads as healthy. The
  # repair is the user's: a `!` negation cannot re-include a file under an
  # excluded directory, so dev names the line and never edits it.
  module Footprint
    extend T::Sig

    # The comment heading dev's block in a repo's .gitignore.
    HEADER = "# dev-managed paths — rematerialized by `dev up` / `dev deps install` / `dev plan`, never committed"

    # A committed path a pattern covers: the path as the user knows it, and
    # the line git matched for its probe as `git check-ignore -v` names it
    # — the file holding the pattern (`.gitignore`, `.git/info/exclude`,
    # a nested `.gitignore`), its line number, the pattern itself.
    class Exclusion < T::Struct
      extend T::Sig

      const :path, String
      const :source, String
      const :line, Integer
      const :pattern, String

      # The `{{x}}` note for the status ledger: the fact, the line, and the
      # repair — the user's, then dev's.
      #
      # @return [String]
      sig { returns(String) }
      def warning
        "{{x}} #{path} is gitignored by #{source}:#{line} (`#{pattern}`) — dev commits it: " \
          "remove or narrow that line, then #{REPAIR_HINT}."
      end
    end

    # Every path dev materializes into a project, from its owner: the
    # activation state first, in the order `dev up` writes it, then the
    # agent links.
    MANAGED_PATHS = T.let(
      [
        *Dev::ProjectShadowenv::GITIGNORE_FOOTPRINT,
        *Dev::ShadowenvPython::GITIGNORE_FOOTPRINT,
        Dev::Deps::CmakeIntegration::GITIGNORE_FOOTPRINT,
        Dev::Deps::LuaRocksIntegration::GITIGNORE_FOOTPRINT,
        Dev::Learnings::Layout::GITIGNORE_FOOTPRINT,
        Dev::Skills::Layout::GITIGNORE_FOOTPRINT,
        Dev::Plan::Workspace::GITIGNORE_FOOTPRINT,
      ].freeze,
      T::Array[String],
    )

    # The paths dev expects a repo to commit, from their owner: the second
    # list beside MANAGED_PATHS, judged the same way and the other way
    # round — git must not ignore any of them.
    COMMITTED_PATHS = T.let(Dev::Learnings::Layout::COMMITTED_FOOTPRINT, T::Array[CommittedPath])

    # The command that repairs a missing line, named in every warning.
    REPAIR_HINT = "run `dev learnings init --gitignore`"

    class << self
      extend T::Sig

      # The committed paths among `paths` that a pattern covers, each with
      # the line git matched. Judged without the index: a file already
      # tracked under a covering pattern is as excluded as the next file
      # beside it, which is the one a capture pass writes. Empty outside a
      # git repo, as `missing` is.
      #
      # @param project_root [Pathname, String]
      # @param paths [Array<CommittedPath>]
      # @return [Array<Exclusion>]
      sig { params(project_root: T.any(Pathname, String), paths: T::Array[CommittedPath]).returns(T::Array[Exclusion]) }
      def excluded(project_root, paths)
        root = Pathname(project_root)
        paths.filter_map { |committed| exclusion(root, committed) }
      end

      # One `{{x}}` note per committed path git ignores: the line that
      # covers it and the repair, in the status ledger that checks it.
      #
      # @param ui [Dev::Ui]
      # @param project_root [Pathname, String]
      # @param paths [Array<CommittedPath>]
      # @return [void]
      sig { params(ui: Dev::Ui, project_root: T.any(Pathname, String), paths: T::Array[CommittedPath]).void }
      def warn_excluded(ui, project_root, paths)
        excluded(project_root, paths).each { |exclusion| ui.note(exclusion.warning) }
      end

      # The paths among `paths` that git does not ignore in the project.
      # Empty outside a git repo (nothing to check against) — the warning is
      # about commits, and there are none to fear there.
      #
      # @param project_root [Pathname, String]
      # @param paths [Array<String>] repo-relative paths
      # @return [Array<String>]
      sig { params(project_root: T.any(Pathname, String), paths: T::Array[String]).returns(T::Array[String]) }
      def missing(project_root, paths)
        ignored = ignored(Pathname(project_root), paths)
        return [] if ignored.nil?

        paths.reject { |path| ignored.include?(path) }
      end

      # One `{{x}}` note per path git does not ignore: a drift fact with
      # its remedy, in the status ledger that checks it.
      #
      # @param ui [Dev::Ui]
      # @param project_root [Pathname, String]
      # @param paths [Array<String>]
      # @return [void]
      sig { params(ui: Dev::Ui, project_root: T.any(Pathname, String), paths: T::Array[String]).void }
      def warn_missing(ui, project_root, paths)
        missing(project_root, paths).each do |path|
          ui.note("{{x}} #{path} is not gitignored — #{REPAIR_HINT}.")
        end
      end

      # The paths among `paths` git ignores in the project, or nil when git
      # cannot say (not a repo, git missing). One git call for the whole
      # list: every check runs over the full footprint, and a process per
      # path is what made `dev up` — and every test through it — pay nine
      # spawns for one answer.
      #
      # @param root [Pathname]
      # @param paths [Array<String>] repo-relative paths
      # @return [Set<String>, nil]
      sig { params(root: Pathname, paths: T::Array[String]).returns(T.nilable(T::Set[String])) }
      def ignored(root, paths)
        return Set.new if paths.empty?

        # Without `--verbose` git prints the ignored paths alone — a path a
        # `!` pattern re-includes is neither printed nor counted — as
        # `<pathname> NUL` each, the path as it was given.
        out, _err, status = Open3.capture3(
          "git", "-C", root.to_s, "check-ignore", "--stdin", "-z",
          stdin_data: paths.map { |path| "#{path}\0" }.join,
        )
        case status.exitstatus
        when 0 then out.split("\0").to_set
        when 1 then Set.new
        end
      rescue SystemCallError
        nil
      end

      # The line git matches for a committed path's probe, or nil when no
      # pattern covers it, the matching pattern is a `!` re-inclusion (git
      # reports those as matches too, exit 0), or git cannot say.
      #
      # @param root [Pathname]
      # @param committed [CommittedPath]
      # @return [Exclusion, nil]
      sig { params(root: Pathname, committed: CommittedPath).returns(T.nilable(Exclusion)) }
      def exclusion(root, committed)
        # `-z` (NUL-delimited fields, so a pattern or source holding a tab or
        # colon cannot mis-split) is only accepted with `--stdin`.
        out, _err, status = Open3.capture3(
          "git", "-C", root.to_s, "check-ignore", "--verbose", "--no-index", "--stdin", "-z",
          stdin_data: "#{committed.probe}\0",
        )
        return unless status.exitstatus == 0

        # `<source> NUL <linenum> NUL <pattern> NUL <pathname> NUL`.
        source, line, pattern, _pathname = out.split("\0")
        return if pattern.nil? || pattern.start_with?("!")

        Exclusion.new(path: committed.path, source: T.must(source), line: Integer(T.must(line)), pattern: pattern)
      rescue SystemCallError
        nil
      end
    end

    # Writes the managed paths into a project's `.gitignore`.
    class Gitignore
      extend T::Sig

      FILENAME = ".gitignore"

      # @param paths [Array<String>] the repo-relative paths to ensure
      sig { params(paths: T::Array[String]).void }
      def initialize(paths: MANAGED_PATHS)
        @paths = paths
      end

      # Ensure every path is ignored: the ones git already ignores (by any
      # pattern, the user's included) are left alone; the rest are added
      # under dev's marker block — appended to the block when it exists,
      # else as a new block at the end of the file. Outside a git repo the
      # check falls back to a literal line match.
      #
      # @param project_root [Pathname, String]
      # @return [Array<String>] the paths added
      sig { params(project_root: T.any(Pathname, String)).returns(T::Array[String]) }
      def apply(project_root)
        root = Pathname(project_root)
        file = root / FILENAME
        lines = file.file? ? file.read.lines(chomp: true) : []
        ignored = Footprint.ignored(root, @paths)
        added = @paths.reject { |path| covered?(path, ignored, lines) }
        return [] if added.empty?

        insert(lines, added)
        file.write("#{lines.join("\n")}\n")
        added
      end

      private

      # @param path [String]
      # @param ignored [Set<String>, nil] what git ignores, nil when git could not say
      # @param lines [Array<String>] the current .gitignore
      # @return [Boolean]
      sig { params(path: String, ignored: T.nilable(T::Set[String]), lines: T::Array[String]).returns(T::Boolean) }
      def covered?(path, ignored, lines)
        return ignored.include?(path) unless ignored.nil?

        lines.any? { |line| line.strip == path }
      end

      # Add the paths inside dev's block: right after its last line when the
      # header exists (the block runs to the next blank line or EOF), else as
      # a fresh block after a separating blank line.
      #
      # @param lines [Array<String>] mutated in place
      # @param paths [Array<String>]
      # @return [void]
      sig { params(lines: T::Array[String], paths: T::Array[String]).void }
      def insert(lines, paths)
        header_at = lines.index(HEADER)
        if header_at
          at = header_at + 1
          at += 1 while at < lines.size && !T.must(lines[at]).strip.empty?
          paths.each_with_index { |path, offset| lines.insert(at + offset, path) }
        else
          lines << "" unless lines.empty? || T.must(lines.last).strip.empty?
          lines << HEADER
          lines.concat(paths)
        end
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "digest"
require "fileutils"
require "pathname"
require "dev/gemfile_lock"
require_relative "lockfile_service"

module Dev
  module Deps
    # What this machine last installed for a checkout: a digest of the
    # lockfiles as the install consumed them, written after the last fully
    # successful install, compared with one O(1) digest at every command
    # start → "lock changed since last install — run dev up".
    #
    # The stamp lives per-machine, outside the repo (never committed), at
    # ~/.dev/state/<project-key>/installed-digest, with the checkout's
    # absolute path beside it in `checkout`. It is content-addressed (no
    # mtimes — git rewrites them) and written only on success, so a
    # crashed install keeps nagging. A missing stamp means never installed —
    # the same nag.
    #
    # A checkout that goes away — a removed clone, a merged worktree —
    # leaves its stamp behind, and the key is a one-way hash of the path,
    # so `checkout` is what makes an orphan recognisable: every stamp
    # write sweeps the state dir of stamps whose checkout is gone, and of
    # stamps naming none. A wrong sweep costs one "run dev up" nag on a
    # checkout that still exists, which dev up heals.
    #
    # The stamp catches sequence drift (a lock bump without dev up), not
    # out-of-band mutation of installed artifacts — that's a deferred
    # doctor-style per-integration sweep. Whether the lock still answers
    # the manifest is LockfileService#drift's question, not the stamp's.
    class InstallStamp
      extend T::Sig

      STAMP_FILE = "installed-digest"
      CHECKOUT_FILE = "checkout"

      # Lockfiles whose contents constitute "what an install consumed", in
      # fixed order for a deterministic digest. Gemfile.lock is included
      # because dev generates it from the gem declarations — it is a lockfile
      # of this system in everything but name — read without the project's
      # own gem's version (GemfileLock#without_own_version): a path gem is
      # pointed at, never installed from the lock, so a release bump of it
      # is not an install change.
      LOCK_FILES = T.let(
        [
          LockfileService::DEPS_LOCK_FILE,
          GemfileLock::FILE_NAME,
        ].freeze,
        T::Array[String],
      )

      # @param project_root [Pathname, String] repo root (holds the lockfiles)
      # @param state_dir [Pathname, String] per-machine state root (default ~/.dev/state)
      sig do
        params(
          project_root: T.any(Pathname, String),
          state_dir: T.any(Pathname, String),
        ).void
      end
      def initialize(project_root:, state_dir: Pathname(File.expand_path("~/.dev/state")))
        @project_root = T.let(Pathname(project_root), Pathname)
        @state_dir = T.let(Pathname(state_dir), Pathname)
      end

      # Whether what this machine last installed is what the lockfiles say
      # now. A checkout with no lockfiles has nothing to install, and is
      # current whatever the stamp says.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def current?
        current = lockfile_digest
        return true unless current

        current == (recorded? ? path.read.strip : nil)
      end

      # @return [Boolean] whether this machine has ever installed the checkout
      sig { returns(T::Boolean) }
      def recorded?
        path.exist?
      end

      # Record the just-installed lockfile state, and the checkout it is
      # the state of. Called only after a fully successful install, so a
      # crashed run leaves the previous stamp (or none) and the nag persists.
      #
      # @return [void]
      sig { void }
      def record!
        digest = lockfile_digest
        return unless digest

        FileUtils.mkdir_p(path.dirname)
        path.write(digest)
        (path.dirname / CHECKOUT_FILE).write(File.expand_path(@project_root.to_s))
      end

      # Remove every stamp in the state dir whose checkout is gone — or
      # which names none (a stamp from before `checkout` was written).
      # Entries without an `installed-digest` are not stamps and stay.
      #
      # @return [Array<Pathname>] the stamp directories removed
      sig { returns(T::Array[Pathname]) }
      def prune_orphans!
        return [] unless @state_dir.directory?

        orphans = @state_dir.children.select { |entry| (entry / STAMP_FILE).file? && !checkout_present?(entry) }
        orphans.each { |entry| FileUtils.rm_rf(entry) }
        orphans
      end

      # @return [Pathname] where this checkout's stamp is, written or not
      sig { returns(Pathname) }
      def path
        @state_dir / project_key / STAMP_FILE
      end

      private

      # SHA-256 over the concatenated lockfile contents (fixed order, missing
      # files marked absent so adding a lockfile changes the digest).
      #
      # @return [String, nil] hex digest, or nil when no lockfile exists
      sig { returns(T.nilable(String)) }
      def lockfile_digest
        paths = LOCK_FILES.map { |name| @project_root / name }
        return nil if paths.none?(&:exist?)

        digest = Digest::SHA256.new
        paths.each do |lock|
          digest << (lock.exist? ? consumed(lock) : "<absent:#{lock.basename}>")
        end
        digest.hexdigest
      end

      # A lockfile's contents as an install consumed them.
      #
      # @param lock [Pathname] an existing lockfile
      # @return [String]
      sig { params(lock: Pathname).returns(String) }
      def consumed(lock)
        text = lock.read
        lock.basename.to_s == GemfileLock::FILE_NAME ? GemfileLock.new(text).without_own_version : text
      end

      # @param stamp_dir [Pathname] a directory holding an `installed-digest`
      # @return [Boolean] the checkout it records still exists
      sig { params(stamp_dir: Pathname).returns(T::Boolean) }
      def checkout_present?(stamp_dir)
        checkout = stamp_dir / CHECKOUT_FILE
        checkout.file? && File.directory?(checkout.read.strip)
      end

      # Per-checkout state key: readable basename + a short path digest so two
      # checkouts of the same project on one machine get independent stamps.
      #
      # @return [String]
      sig { returns(String) }
      def project_key
        expanded = File.expand_path(@project_root.to_s)
        "#{File.basename(expanded)}-#{Digest::SHA256.hexdigest(expanded)[0, 8]}"
      end
    end
  end
end

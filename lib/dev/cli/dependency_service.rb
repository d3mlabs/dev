# typed: strict
# frozen_string_literal: true

require "dev/deps"
require "dev/deps/config"
require "dev/deps/dependency_manifest_store"
require "dev/deps/install_stamp"
require "dev/deps/lockfile_service"
require_relative "lifecycle_fault"

module Dev
  module Cli
    # The dependency state's front for the command use case: the lock
    # written from the manifest (lock, lock_all), the guard policy before a
    # command runs, the current drift messages, and the installed-stamp
    # write (installed!) after a stamping command succeeds.
    #
    # Three layers of state — the manifest (dependencies.rb), the lock
    # (deps.lock) and what this machine last installed — and two questions
    # at every command start, oldest layer first (a manifest the lock does
    # not answer implies a stale install; fixing them in order is the happy
    # path): does the lock answer the manifest (LockfileService#drift), and
    # is the lock what was last installed (InstallStamp#current?). Each
    # message names the verb that fixes it.
    class DependencyService
      extend T::Sig

      # Raised by the guard in CI, where a stale dependency state is a
      # pipeline bug, not a reminder.
      class StaleDependencyStateError < RuntimeError; end

      # A name given to lock is not one the manifest declares.
      class UnknownDeclarationError < ArgumentError; end

      # A lock was asked for on a dev.yml whose `targets:` this dev cannot
      # read (LifecycleFault): the Gemfile and the gemspecs are written from
      # the targets, so a render without them would be the wrong one.
      class UnreadableTargetsError < RuntimeError; end

      NEVER_LOCKED = T.let("#{Dev::Deps::Integration::MANIFEST_FILE} has never been locked — run dev deps update".freeze, String)
      NEVER_INSTALLED = "dependencies have never been installed on this machine — run dev up"
      LOCK_CHANGED = "lockfiles changed since the last install — run dev up"

      # @param manifest_store [Dev::Deps::DependencyManifestStore] the project's dependencies.rb, present or not
      # @param lockfile_service [Dev::Deps::LockfileService] the project's lock
      # @param install_stamp [Dev::Deps::InstallStamp] what this machine last installed
      # @param env [String] "ci" or "dev" (Dev::Deps.detect_env): where a
      #   stale state is a pipeline bug rather than a reminder
      # @param lifecycle_fault [LifecycleFault, nil] why this dev could not
      #   read dev.yml's `targets:`, when it could not
      sig do
        params(
          manifest_store: Dev::Deps::DependencyManifestStore,
          lockfile_service: Dev::Deps::LockfileService,
          install_stamp: Dev::Deps::InstallStamp,
          env: String,
          lifecycle_fault: T.nilable(LifecycleFault),
        ).void
      end
      def initialize(manifest_store:, lockfile_service:, install_stamp:, env: Dev::Deps.detect_env, lifecycle_fault: nil)
        @manifest_store = manifest_store
        @lockfile_service = lockfile_service
        @install_stamp = install_stamp
        @env = env
        @lifecycle_fault = lifecycle_fault
      end

      # Lock the named declarations: their pins and what they need move,
      # every other pin stays.
      #
      # @param names [Array<String>] names the manifest declares
      # @return [Dev::Deps::LockfileService::Outcome]
      # @raise [UnknownDeclarationError] when a name is not in the manifest
      # @raise [UnreadableTargetsError] when dev.yml's `targets:` could not be read
      # @raise [Dev::Deps::ManifestNotFoundError] when there is no manifest
      sig { params(names: T::Array[String]).returns(Dev::Deps::LockfileService::Outcome) }
      def lock(names)
        targets_readable!
        declarations = read_manifest.declarations
        known = declarations.map(&:name).uniq
        unknown = names - known
        if unknown.any?
          raise UnknownDeclarationError,
            "#{Dev::Deps::Integration::MANIFEST_FILE} declares no #{unknown.join(", ")} — its declarations are: #{known.sort.join(", ")}"
        end

        @lockfile_service.lock(declarations.select { |decl| names.include?(decl.name) }, within: declarations)
      end

      # Lock every declaration: every pin moves to the newest its
      # declaration admits.
      #
      # @return [Dev::Deps::LockfileService::Outcome]
      # @raise [UnreadableTargetsError] when dev.yml's `targets:` could not be read
      # @raise [Dev::Deps::ManifestNotFoundError] when there is no manifest
      sig { returns(Dev::Deps::LockfileService::Outcome) }
      def lock_all
        targets_readable!
        @lockfile_service.lock_all(read_manifest.declarations)
      end

      # All current drift messages, oldest layer first.
      #
      # @return [Array<String>] empty when everything is in sync
      sig { returns(T::Array[String]) }
      def messages
        [lock_message, install_message].compact
      end

      # The guard at every command start. Warn on workstations; error in CI.
      #
      # Before the install itself (`installing: true` — the command that
      # writes the stamp) only the lock question is asked: a stale install
      # is what that command fixes, and a lock behind the manifest is what
      # it cannot — it would install the stale lock, and the target bind
      # would refuse later with a remedy aimed at dev.yml (dev#831).
      #
      # @param installing [Boolean] whether the command is the install remediation
      # @return [void]
      # @raise [StaleDependencyStateError] in CI, when a layer asked about is stale
      sig { params(installing: T::Boolean).void }
      def guard!(installing: false)
        stale_messages = installing ? [lock_message].compact : messages
        return if stale_messages.empty?

        if @env == "ci"
          raise StaleDependencyStateError,
            "stale dependency state:\n#{stale_messages.map { |m| "  #{m}" }.join("\n")}"
        end

        stale_messages.each { |m| $stderr.puts "dev: warning: #{m}" }
      end

      # Record the installed stamp after a fully-successful provisioning
      # command, and sweep the stamps of checkouts that are gone while at
      # it. Callers reach this only when execution didn't raise, so a
      # failed install keeps nagging.
      #
      # @return [void]
      sig { void }
      def installed!
        @install_stamp.record!
        @install_stamp.prune_orphans!
      end

      private

      # @return [void]
      # @raise [UnreadableTargetsError] when dev.yml's `targets:` could not be read
      sig { void }
      def targets_readable!
        fault = @lifecycle_fault
        return if fault.nil?

        raise UnreadableTargetsError,
          "dev deps update writes the Gemfile and the gemspecs from dev.yml's targets:, which this dev cannot read — " \
            "#{fault.message} — fix the declaration, or upgrade dev to the one it was written for"
      end

      # @return [Dev::Deps::Config] the manifest, read
      # @raise [Dev::Deps::ManifestNotFoundError] when there is no manifest
      sig { returns(Dev::Deps::Config) }
      def read_manifest
        @manifest_store.read
      end

      # Does the lock answer the manifest? A project without a manifest
      # declares nothing and has nothing to answer. One that declares and
      # was never locked is told so; one whose lock no longer answers it is
      # told what is not locked and what is no longer declared. A manifest
      # that cannot be read is a state to fix, reported like the others: the
      # guard runs before every command, and the one verb that reads the
      # manifest for real is the remediation, not the thing to block.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def lock_message
        return nil unless @manifest_store.exists?

        begin
          declarations = read_manifest.declarations
        rescue StandardError, ScriptError => e
          return "#{Dev::Deps::Integration::MANIFEST_FILE} cannot be read (#{e.message.lines.first&.strip}) — fix it, then run dev deps update"
        end
        return nil if declarations.empty?

        drift = @lockfile_service.drift(declarations)
        return NEVER_LOCKED unless drift.locked
        return nil if drift.none?

        details = []
        details << "not locked: #{drift.unanswered.map(&:name).join(", ")}" if drift.unanswered.any?
        details << "no longer declared: #{drift.orphans.map(&:name).join(", ")}" if drift.orphans.any?
        if details.empty?
          # Only a locker's own file is behind: the lock answers the manifest.
          return "#{drift.stale.join(", ")}: the dev regions are out of step with #{Dev::Deps::Integration::MANIFEST_FILE} " \
            "and dev.yml — run dev deps update"
        end

        details << "out of step: #{drift.stale.join(", ")}" if drift.stale.any?
        "#{Dev::Deps::LockfileStore::DEPS_LOCK_FILE} no longer answers #{Dev::Deps::Integration::MANIFEST_FILE} " \
          "(#{details.join("; ")}) — run dev deps update"
      end

      # Is the lock what this machine last installed?
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def install_message
        return nil if @install_stamp.current?

        @install_stamp.recorded? ? LOCK_CHANGED : NEVER_INSTALLED
      end
    end

    # The null service for runs outside any project: with no dev.yml there is
    # no dependency state to check or stamp, so the guard and the stamp are
    # honest no-ops — the command pipeline stays uniform instead of branching
    # on project presence at every guard touchpoint.
    class NoProjectDependencyService < DependencyService
      extend T::Sig

      # No collaborators: there is no project to be stale about.
      sig { void }
      def initialize; end

      # @return [Array<String>] always empty
      sig { returns(T::Array[String]) }
      def messages
        []
      end

      # @param installing [Boolean]
      # @return [void]
      sig { params(installing: T::Boolean).void }
      def guard!(installing: false); end

      # @return [void]
      sig { void }
      def installed!; end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "dev/deps"
require "dev/deps/dependency_manifest_store"
require "dev/deps/install_stamp"
require "dev/deps/lockfile_service"
require "dev/deps/pin_service"

module Dev
  module Cli
    # The dependency state's front for the command use case: the guard
    # policy before a command runs, the current drift messages, and the
    # installed-stamp write (lock!) after a stamping command succeeds.
    #
    # Three layers of state — the manifest (dependencies.rb), the lock
    # (deps.lock) and what this machine last installed — and two questions
    # at every command start, oldest layer first (a manifest the lock does
    # not answer implies a stale install; fixing them in order is the happy
    # path): does the lock answer the manifest (LockfileStore#drift), and
    # is the lock what was last installed (InstallStamp#current?). Each
    # message names the verb that fixes it.
    class DependencyService
      extend T::Sig

      # Raised by the guard in CI, where a stale dependency state is a
      # pipeline bug, not a reminder.
      class StaleDependencyStateError < RuntimeError; end

      NEVER_LOCKED = T.let("#{Dev::Deps::Integration::MANIFEST_FILE} has never been locked — run dev deps update".freeze, String)
      NEVER_INSTALLED = "dependencies have never been installed on this machine — run dev up"
      LOCK_CHANGED = "lockfiles changed since the last install — run dev up"

      # @param manifest_store [Dev::Deps::DependencyManifestStore] the project's dependencies.rb, present or not
      # @param lockfile_service [Dev::Deps::LockfileService] the project's lock
      # @param match [Dev::Deps::PinService] reads the lock's pins against the manifest
      # @param install_stamp [Dev::Deps::InstallStamp] what this machine last installed
      # @param env [String] "ci" or "dev" (Dev::Deps.detect_env): where a
      #   stale state is a pipeline bug rather than a reminder
      sig do
        params(
          manifest_store: Dev::Deps::DependencyManifestStore,
          lockfile_service: Dev::Deps::LockfileService,
          match: Dev::Deps::PinService,
          install_stamp: Dev::Deps::InstallStamp,
          env: String,
        ).void
      end
      def initialize(manifest_store:, lockfile_service:, match:, install_stamp:, env: Dev::Deps.detect_env)
        @manifest_store = manifest_store
        @lockfile_service = lockfile_service
        @match = match
        @install_stamp = install_stamp
        @env = env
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
      # @return [void]
      # @raise [StaleDependencyStateError] in CI, when any project layer is stale
      sig { void }
      def guard!
        stale_messages = messages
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
      def lock!
        @install_stamp.record!
        @install_stamp.prune_orphans!
      end

      private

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
          declarations = @manifest_store.read.declarations
        rescue StandardError, ScriptError => e
          return "#{Dev::Deps::Integration::MANIFEST_FILE} cannot be read (#{e.message.lines.first&.strip}) — fix it, then run dev deps update"
        end
        return nil if declarations.empty?

        drift = @lockfile_service.drift(declarations:, match: @match)
        return NEVER_LOCKED unless drift.locked
        return nil if drift.none?

        details = []
        details << "not locked: #{drift.unanswered.map(&:name).join(", ")}" if drift.unanswered.any?
        details << "no longer declared: #{drift.orphans.map(&:name).join(", ")}" if drift.orphans.any?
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

      # @return [void]
      sig { void }
      def guard!; end

      # @return [void]
      sig { void }
      def lock!; end
    end
  end
end

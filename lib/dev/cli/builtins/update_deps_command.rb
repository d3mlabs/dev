# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/cli/dependency_service"
require "dev/deps"
require "dev/deps/brew_repository"
require "dev/deps/environment"
require "dev/deps/integration"
require "dev/deps/lockfile"
require "dev/deps/lockfile_service"
require "dev/deps/selection"
require "dev/deps/selection_rule"

module Dev
  module Cli
    module Builtins
      # `dev deps update [<name>…]`: write the lock from dependencies.rb —
      # the one verb that writes it. Bare, it moves every pin to the newest
      # version its declaration admits, after `brew update` so the brew
      # index it reads is today's (`bundle lock --update`). Naming
      # declarations moves those and what they need, and no other pin
      # (`bundle update <gem>`). The lock is the dependency service's to
      # write; the command reads the names, says what moved, and names the
      # formulae the image build would compile from source.
      class UpdateDepsCommand < BuiltinCommand
        extend T::Sig

        # The environment and env of an image build's `dev deps install`
        # (bin/docker-install-build-deps.sh runs it on a Linux host, before
        # the image's marker exists, under CI=true).
        IMAGE_ENVIRONMENT = T.let(Dev::Deps::Environment::Host.new(os: :linux), Dev::Deps::Environment)
        IMAGE_ENV = "ci"

        # @param dependency_service [DependencyService] the project's
        #   dependency state: what writes the lock
        sig { params(dependency_service: DependencyService).void }
        def initialize(dependency_service:)
          super()
          @dependency_service = dependency_service
        end

        sig { override.returns(String) }
        def desc
          "Resolve dependency constraints and write lockfiles: every pin moves, or only the named declarations and what they need"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "declaration", optional: true, repeated: true,
              desc: "a dependencies.rb declaration to move to the newest version it admits, with what it needs; " \
                "every other pin is kept (default: every pin moves)",
            ),
          ]
        end

        # dev deps update IS the remediation for a stale manifest — nagging before
        # it would block the very fix being run.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          names = args.positionals
          outcome = names.empty? ? @dependency_service.lock_all : @dependency_service.lock(names)

          report_moves(outcome, named: names)
          preflight_bottles(outcome.lockfile)
          # The lock may change without a move — a pin gaining the source it
          # lacked — so the lock, not the move list, says whether there is
          # anything for dev up to install.
          if outcome.current?
            puts "dev: deps.lock is current."
          else
            puts "dev: lockfiles updated — now run dev up to install."
          end
        rescue Dev::Deps::ManifestNotFoundError
          # A project without a manifest declares nothing: nothing to
          # resolve, nothing to lock, and no lock written to say so.
          puts "dev: no #{Dev::Deps::Integration::MANIFEST_FILE} — nothing to lock."
        end

        private

        # Say what moved, and nothing about what did not: a lock has as many
        # pins as the project has dependencies, and listing the kept ones
        # grows with it while saying nothing. A move says which rule chose
        # the version where another rule could have — the series head
        # (`v1 → v1.3.0`) or, beside heads the ask did not cover, the
        # greatest satisfying tag — so a pin that followed a rolled-back
        # head reads as what it is; the rule accounts for itself
        # (SelectionRule#explanation). The one unmoved pin that gets a line
        # is one the author named: silence would read as "ignored", so it
        # is said unchanged, with the rule that confirmed it.
        #
        # @param outcome [Dev::Deps::LockfileService::Outcome]
        # @param named [Array<String>] the declarations the author named
        # @return [void]
        sig { params(outcome: Dev::Deps::LockfileService::Outcome, named: T::Array[String]).void }
        def report_moves(outcome, named:)
          moves = outcome.moves
          moves.each do |move|
            if move.from.nil?
              puts "dev: added #{move.id.name} #{move.to}#{explained(move.rule)}"
            elsif move.to.nil?
              puts "dev: dropped #{move.id.name} #{move.from}"
            else
              puts "dev: moved #{move.id.name} #{move.from} → #{move.to}#{explained(move.rule)}"
            end
          end
          moved = moves.map(&:id)
          outcome.lockfile.pins.each do |pin|
            next unless named.include?(pin.name) && !moved.include?(pin.id)

            puts "dev: #{pin.name} #{pin.version} unchanged#{explained(pin.rule)}"
          end
        end

        # @param rule [Dev::Deps::SelectionRule, nil] the rule that chose a version
        # @return [String] the rule's account, parenthesised, or nothing
        sig { params(rule: T.nilable(Dev::Deps::SelectionRule)).returns(String) }
        def explained(rule)
          explanation = rule&.explanation
          explanation ? " (#{explanation})" : ""
        end

        # Name each formula the image build would compile from source: a
        # missing bottle for the image platform is the usual reason an image
        # build is slow or breaks, and `dev deps update` is the moment the lock
        # learns which formulae those are.
        #
        # Which formulae the image build installs is the installer's selection
        # for that build (bin/docker-install-build-deps.sh: the build group's
        # brew formulae, on a Linux host, under CI=true) — asked of the same
        # predicate, so a formula gated to another host is never named.
        #
        # @param resolved [Dev::Deps::Lockfile] the lock just written
        # @return [void]
        sig { params(resolved: Dev::Deps::Lockfile).void }
        def preflight_bottles(resolved)
          image_deps = resolved.installable(
            env: IMAGE_ENV, environment: IMAGE_ENVIRONMENT,
            selection: Dev::Deps::Selection.new(groups: [:build], integration_types: [:brew]),
          )
          image_deps.each do |dep|
            next unless dep.metadata["format"] == Dev::Deps::BrewRepository::FORMAT_SOURCE

            puts "dev: #{dep.name} has no #{Dev::Deps::BrewRepository::IMAGE_BOTTLE_TAG} bottle — " \
              "the image build compiles it from source."
          end
        end
      end
    end
  end
end

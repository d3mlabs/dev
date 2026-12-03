# typed: strict
# frozen_string_literal: true

require "digest"
require "pathname"
require "dev/cli/command"
require "dev/deps"
require "dev/deps/brew_repository"
require "dev/deps/installer"
require "dev/deps/integration_needs"
require "dev/deps/lockfile"
require "dev/deps/pin_carryover"
require "dev/deps/registry"
require "dev/deps/resolver"
require "dev/deps/scoped_declaration"
require "dev/deps/selection"
require "dev/deps/unlock_set"
require "dev/deps/local_store"
require "dev/environment_image"

module Dev
  module Cli
    module Builtins
      # `dev deps update [<name>…]`: resolve the dependencies.rb declarations
      # and write the lockfiles — the one verb that writes the lock. Bare, it
      # moves every pin to the newest version its declaration admits, after
      # `brew update` so the brew index it reads is today's (`bundle lock
      # --update`). Naming declarations moves those and what they need, and
      # keeps every other pin the lock can keep (`bundle update <gem>`;
      # PinCarryover has the rule). The universe it resolves against comes
      # from the registry it is given — what dev's integrations contribute
      # for a project — and the resolver over that universe from a factory,
      # so a test scripts both without reaching into either.
      class UpdateDepsCommand < BuiltinCommand
        extend T::Sig

        # Builds the resolver over a universe: the repositories and schemes
        # the registry contributed and the needs table, in that order
        # (positional: Sorbet's proc types have no keyword parameters).
        ResolverFactory = T.type_alias do
          T.proc.params(
            repositories: T::Hash[Symbol, Dev::Deps::Repository],
            schemes: T::Hash[Symbol, Dev::Deps::VersionScheme],
            needs: T::Hash[Symbol, T::Array[Dev::Deps::ScopedDeclaration]],
          ).returns(Dev::Deps::Resolver)
        end

        # A positional that is not a declaration of the manifest.
        class UnknownDeclarationError < ArgumentError; end

        # The host and env axes of an image build's `dev deps install`
        # (bin/docker-install-build-deps.sh runs it on Linux under CI=true).
        IMAGE_HOST = "linux"
        IMAGE_ENV = "ci"
        # The pin types that are interpreters: installed before the lockers
        # run, since the lockers' tools run under them.
        INTERPRETER_TYPES = T.let(%i[ruby python].freeze, T::Array[Symbol])

        # @param registry [T.class_of(Dev::Deps::Registry)] what dev's integrations
        #   contribute for a project: repositories, schemes, lockers, host integrations
        # @param resolver_factory [ResolverFactory] builds the resolver over the universe
        sig { params(registry: T.class_of(Dev::Deps::Registry), resolver_factory: ResolverFactory).void }
        def initialize(
          registry: Dev::Deps::Registry,
          resolver_factory: ->(repositories, schemes, needs) { Dev::Deps::Resolver.new(repositories:, schemes:, needs:) }
        )
          super()
          @registry = registry
          @resolver_factory = resolver_factory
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
          project = context.project!
          project_root = project.root

          deps_rb = project_root / "dependencies.rb"
          Dev::Deps.reset!
          Kernel.load(deps_rb.to_s) if deps_rb.exist?

          deps_config = Dev::Deps.last_config || Dev::Deps.define {}
          declarations = deps_config.declarations
          unlock = unlock_set(args, declarations)

          # The needs table: each integration's own manifest, so a declaration
          # pulls the tooling its integration shells to into this project's
          # lock.
          needs = Dev::Deps::IntegrationNeeds.new.table(@registry.integration_classes)
          repositories = @registry.repositories(project_root: project_root)
          refresh_brew_index(repositories, declarations) if unlock.all?
          resolver = @resolver_factory.call(repositories, @registry.schemes, needs)

          # The Resolver is a pure function of the declarations and the
          # universe; which pin the lock being written takes — today's or the
          # one on disk — is a question about that lock, answered here against
          # the lock on disk (PinCarryover), once per resolution. That includes
          # a declaration whose registry did not answer: a subset re-lock keeps
          # the lock's pin for one it would carry anyway, and any
          # other re-lock surfaces the registry's failure. The needs'
          # declarations are part of what the resolution answered.
          lockfile = Dev::Deps::Lockfile.new(dir: project_root)
          previous = lockfile.read_for_relock
          carryover = Dev::Deps::PinCarryover.new(schemes: @registry.schemes)
          answered = declarations + needs.values.flatten

          # Interpreters before lockers: the lockers run their ecosystem tool
          # under the project's shadowenv (bundle lock under the project Ruby),
          # and a fresh checkout has no .shadowenv.d yet — wrapping alone would
          # solve under the ambient Ruby. So the interpreter pins are
          # resolved and installed first, through brew like any formula, which
          # activates them; the Gemfile's ruby directive is the locked version.
          # The carry-over runs on this resolution too: the Ruby that bundle
          # lock runs under must be the one the lock is about to keep.
          # Only the interpreter pins install here — whatever else that
          # resolution carries (an integration's needs) waits for dev up.
          interpreter_declarations = declarations.select { |decl| INTERPRETER_TYPES.include?(decl.integration) }
          interpreters = carryover.apply(
            declarations: answered, previous:, resolved: resolver.resolve(interpreter_declarations), unlock:,
          ).pins.select { |dep| INTERPRETER_TYPES.include?(dep.integration) }
          install_interpreters!(project, interpreters, ui: context.ui) if interpreters.any?

          # Lock, then resolve: integrations whose ecosystem tool owns the
          # whole-set solve (bundler) materialize their tool lockfile first, so
          # the repositories read an already-solved universe. The tool is told
          # what floats; it keeps the rest of its own lockfile.
          lockers = @registry.lockers(
            project_root: project_root,
            ruby_version: interpreters.find { |dep| dep.integration == :ruby }&.version,
          )
          declarations.group_by(&:integration).each do |integration, typed_declarations|
            lockers[integration]&.lock(typed_declarations, unlock:)
          end

          outcome = carryover.apply(declarations: answered, previous:, resolved: resolver.resolve(declarations), unlock:)
          # An image's identity is a function of its pin and of dev's template
          # (EnvironmentImage); the lock stores it so a dev with another
          # template refuses the entry as stale instead of re-minting it.
          resolved = Dev::EnvironmentImage.stamp(outcome.pins)
          # Record the manifest digest so the staleness check can tell whether
          # dependencies.rb changed after this resolution (Dev::Deps::Staleness).
          manifest_digest = deps_rb.exist? ? Digest::SHA256.file(deps_rb.to_s).hexdigest : nil
          lock_path = project_root / Dev::Deps::Lockfile::DEPS_LOCK_FILE
          before = lock_path.exist? ? lock_path.read : nil
          lockfile.lock(resolved, manifest_digest:)
          report_moves(outcome)
          preflight_bottles(resolved)
          # The lock may change without a move — a pin gaining the source it
          # lacked, a manifest digest — so the file, not the move list, says
          # whether there is anything for dev up to install.
          if lock_path.exist? && lock_path.read == before
            puts "dev: deps.lock is current."
          else
            puts "dev: lockfiles updated — now run dev up to install."
          end
        end

        private

        # What the author floats: the names given, or everything.
        #
        # @param args [Cli::ParsedArgs]
        # @param declarations [Array<Dev::Deps::ScopedDeclaration>] the manifest's
        # @return [Dev::Deps::UnlockSet]
        # @raise [UnknownDeclarationError] when a name is not in the manifest
        sig { params(args: Cli::ParsedArgs, declarations: T::Array[Dev::Deps::ScopedDeclaration]).returns(Dev::Deps::UnlockSet) }
        def unlock_set(args, declarations)
          names = args.positionals
          return Dev::Deps::UnlockSet.all if names.empty?

          known = declarations.map(&:name).uniq
          unknown = names - known
          if unknown.any?
            raise UnknownDeclarationError,
              "dev deps update: dependencies.rb declares no #{unknown.join(", ")} — its declarations are: #{known.sort.join(", ")}"
          end

          Dev::Deps::UnlockSet.new(names:)
        end

        # Refresh brew's index before a bare update, when the manifest has
        # anything brew answers for: the verb asks for today's version of
        # every formula, and today is the clock's, not the writing machine's
        # last `brew update`. A refresh that fails — offline, or a prefix
        # this user cannot write — is a warning: the resolution reads the
        # index brew has, and the lock diff shows what it read.
        #
        # @param repositories [Hash{Symbol => Dev::Deps::Repository}] the resolution's universes
        # @param declarations [Array<Dev::Deps::ScopedDeclaration>] the manifest's
        # @return [void]
        sig { params(repositories: T::Hash[Symbol, Dev::Deps::Repository], declarations: T::Array[Dev::Deps::ScopedDeclaration]).void }
        def refresh_brew_index(repositories, declarations)
          brew = declarations.filter_map { |decl| repositories[decl.integration] }.find { |repo| repo.is_a?(Dev::Deps::BrewRepository) }
          return unless brew.is_a?(Dev::Deps::BrewRepository)

          brew.refresh_index!
        rescue Dev::Deps::BrewRepository::IndexRefreshError => e
          $stderr.puts "dev: warning: #{e.message} — resolving against the index brew has"
        end

        # Say what moved, and nothing about what did not: a lock has as many
        # pins as the project has dependencies, and listing the kept ones
        # grows with it while saying nothing. A bare update moves whatever
        # is newer; a subset re-lock says why each move it made beyond the
        # names given (a changed declaration, a pin the lock could not
        # keep), so a move the author did not name is visible with its
        # cause. A move says which rule chose the version where another
        # rule could have — the series head (`v1 → v1.3.0`) or, beside
        # heads the ask did not cover, the greatest satisfying tag — so a
        # pin that followed a rolled-back head reads as what it is; the rule
        # accounts for itself (SelectionRule#explanation). The one unmoved
        # pin that gets a line is one the author named: silence would read
        # as "ignored", so it is said unchanged, with the rule that
        # confirmed it. A pin kept because its registry did not answer is
        # named with the registry's refusal: the lock is right, but the
        # next re-lock that needs that registry will want what the message
        # asks for.
        #
        # @param outcome [Dev::Deps::PinCarryover::Outcome]
        # @return [void]
        sig { params(outcome: Dev::Deps::PinCarryover::Outcome).void }
        def report_moves(outcome)
          outcome.moved.each do |move|
            explained = [move.from.nil? ? nil : move.reason, move.rule&.explanation].compact
            detail = explained.empty? ? "" : " (#{explained.join("; ")})"
            if move.from.nil?
              puts "dev: added #{move.name} #{move.to}#{detail}"
            else
              puts "dev: moved #{move.name} #{move.from} → #{move.to}#{detail}"
            end
          end
          outcome.unchanged.each do |pin|
            explanation = pin.rule&.explanation
            puts "dev: #{pin.name} #{pin.version} unchanged#{explanation ? " (#{explanation})" : ""}"
          end
          outcome.unreachable.each do |kept|
            puts "dev: kept (registry unreachable): #{kept.pin.name} #{kept.pin.version} — #{kept.error.message}"
          end
        end

        # Install the resolved interpreter pins through the brew integration —
        # the same install `dev deps install` would run for them, bottle,
        # verification and activation included — so the lockers that follow
        # run under the interpreters the lock is about to pin. One frame, as
        # the Installer would open for the batch.
        #
        # @param project [ProjectContext]
        # @param interpreters [Array<Dev::Deps::Dependency>] the :ruby/:python pins
        # @param ui [Dev::Ui] what the install says its work through
        # @return [void]
        sig { params(project: ProjectContext, interpreters: T::Array[Dev::Deps::Dependency], ui: Dev::Ui).void }
        def install_interpreters!(project, interpreters, ui:)
          integrations = @registry.host_integrations(
            project_root: project.root, project_name: project.name, store: Dev::Deps::LocalStore.new, ui:,
          )
          keys = interpreters.map(&:integration).uniq.join("+")
          ui.frame("#{keys}: #{interpreters.size} #{interpreters.size == 1 ? "pin" : "pins"}") do
            integrations.fetch(:brew).install_all(interpreters)
          end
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
        # @param resolved [Array<Dev::Deps::Dependency>] the resolution just locked
        # @return [void]
        sig { params(resolved: T::Array[Dev::Deps::Dependency]).void }
        def preflight_bottles(resolved)
          image_deps = Dev::Deps::Installer.select(
            resolved, env: IMAGE_ENV, host: IMAGE_HOST,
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

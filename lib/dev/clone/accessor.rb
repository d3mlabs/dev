# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/clone/repo_spec"
require "dev/clone/gh_cloner"
require "dev/cd/hook_installer"
require "dev/settings"
require "dev/shell_rc_hook"

module Dev
  module Clone
    # Dispatch for `dev clone …` — clone a GitHub repo via the user's gh auth
    # into the canonical checkout layout under the search root ($DEV_CD_ROOT,
    # default ~/src): `github.com/<org>/<repo>`, spelled as GitHub spells
    # the repo rather than as the target was typed. Clone only — no `dev up`:
    # provisioning stays a deliberate second step, where credential prompts
    # are expected.
    #
    # The human command is `dev clone [<org>/]<repo>` (bare names expand
    # under the `default_org` setting), handled by the installed shell
    # wrapper (the same one that powers `dev cd`); the wrapper calls the
    # hidden plumbing mode, which clones and then prints exactly the
    # destination's absolute path on stdout (the wrapper `builtin cd`s
    # into it).
    #
    # A bare `dev clone …` reaching this process means the wrapper isn't
    # active in the calling shell. Unlike `dev cd`, the clone still happens —
    # it is the useful work, and on a fresh machine `dev clone` runs before
    # any hook exists — then the hook self-heals and the destination is
    # explained instead of landed in.
    class Accessor
      extend T::Sig

      # `dev clone` was invoked with the wrong arguments.
      class UsageError < RuntimeError; end

      # The canonical destination already exists on disk.
      class DestinationExistsError < RuntimeError; end

      # @param root [String, Pathname] checkout root (default: $DEV_CD_ROOT, else ~/src)
      # @param cloner [Dev::Clone::GhCloner]
      # @param hook_installer [Dev::Cd::HookInstaller]
      # @param settings [Dev::Settings] source of the default_org key
      sig do
        params(
          root: T.any(String, Pathname),
          cloner: GhCloner,
          hook_installer: Dev::Cd::HookInstaller,
          settings: Dev::Settings,
        ).void
      end
      def initialize(root: ENV["DEV_CD_ROOT"] || (Pathname(Dir.home) / "src"),
                     cloner: GhCloner.new, hook_installer: Dev::Cd::HookInstaller.new,
                     settings: Dev::Settings.new)
        @root = T.let(Pathname(root).expand_path, Pathname)
        @cloner = cloner
        @hook_installer = hook_installer
        @settings = settings
      end

      # Clone a repo into its canonical checkout path: the one GitHub spells,
      # whatever casing (or pre-rename name) the target used.
      #
      # @param target [String] "<repo>" or "<org>/<repo>"
      # @param plumbing [Boolean] the shell wrapper is calling: print the
      #   destination on stdout instead of announcing it on stderr
      # @param out [IO, StringIO] stdout (the machine-readable payload only)
      # @param err [IO, StringIO] stderr (progress, diagnostics and hints)
      # @return [void]
      # @raise [RepoSpec::MalformedRepoError] when the target isn't "<repo>" or "<org>/<repo>"
      # @raise [RepoSpec::MissingDefaultOrgError] on a bare "<repo>" with no default_org setting
      # @raise [DestinationExistsError] when a checkout of the repo already exists
      # @raise [GhCloner::LookupFailedError] when gh cannot name the repo
      # @raise [GhCloner::CloneFailedError] when the clone itself fails
      sig do
        params(
          target: String,
          plumbing: T::Boolean,
          out: T.any(IO, StringIO),
          err: T.any(IO, StringIO),
        ).void
      end
      def run(target, plumbing:, out: $stdout, err: $stderr)
        typed = RepoSpec.parse(target, default_org: @settings.default_org)
        # Before the lookup: an existing checkout needs no network. After it
        # again: the canonical name may differ beyond casing.
        refuse_existing(typed)
        spec = RepoSpec.parse(@cloner.canonical_full_name(typed.full_name))
        refuse_existing(spec)

        destination = @root / spec.relative_path
        @cloner.clone(spec.full_name, destination)
        plumbing ? out.puts(destination) : announce(spec, destination, err:)
      end

      private

      # @param spec [Dev::Clone::RepoSpec]
      # @return [void]
      # @raise [DestinationExistsError] when a checkout of spec's repo exists
      sig { params(spec: RepoSpec).void }
      def refuse_existing(spec)
        existing = existing_checkout(spec)
        return unless existing

        raise DestinationExistsError, "#{existing} already exists — jump there with `dev cd #{existing.basename}`"
      end

      # The checkout already holding spec's repo, at any casing of its org
      # and name: GitHub compares both case-insensitively, the filesystem
      # may not.
      #
      # @param spec [Dev::Clone::RepoSpec]
      # @return [Pathname, nil]
      sig { params(spec: RepoSpec).returns(T.nilable(Pathname)) }
      def existing_checkout(spec)
        org_dir = child_named(@root / RepoSpec::HOST, spec.org)
        org_dir && child_named(org_dir, spec.name)
      end

      # @param dir [Pathname]
      # @param name [String]
      # @return [Pathname, nil] the subdirectory whose name matches, case-insensitively
      sig { params(dir: Pathname, name: String).returns(T.nilable(Pathname)) }
      def child_named(dir, name)
        return nil unless dir.directory?

        dir.children.find { |child| child.directory? && child.basename.to_s.casecmp?(name) }
      end

      # Report a hook-less clone: where it landed, and how to get the landing
      # behavior next time. Also self-heals the hook — a fresh machine's first
      # `dev clone` runs before any `dev up` had a chance to install it.
      #
      # @param spec [Dev::Clone::RepoSpec]
      # @param destination [Pathname]
      # @param err [IO, StringIO]
      # @return [void]
      sig { params(spec: RepoSpec, destination: Pathname, err: T.any(IO, StringIO)).void }
      def announce(spec, destination, err:)
        err.puts "dev: cloned #{spec.full_name} to #{destination}"
        err.puts "dev: #{landing_hint(destination)}"
      end

      # How to land in checkouts next time, after ensuring there is a hook
      # to activate. Off a tty the ensure writes nothing (ShellRcHook), so
      # an RC still without the hook afterwards means no human terminal to
      # hook.
      #
      # @param destination [Pathname]
      # @return [String]
      sig { params(destination: Pathname).returns(String) }
      def landing_hint(destination)
        @hook_installer.ensure_installed
        if @hook_installer.installed?
          "the dev shell hook is installed but not active in this shell — open a new shell (or source your shell RC) " \
            "and `dev clone` will land you in the checkout. For now: cd #{destination}"
        else
          "no shell hook installed (not an interactive terminal). Jump there with: cd #{destination}"
        end
      rescue Dev::ShellRcHook::UnsupportedShellError => e
        "#{e.message}. Jump there with: cd #{destination}"
      end
    end
  end
end

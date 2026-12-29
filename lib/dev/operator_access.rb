# typed: strict
# frozen_string_literal: true

require "dev/runner_registry"
require "dev/ui"

module Dev
  # What the operator's own gh login must be able to do before `dev runner
  # register` changes anything on the host, or `dev runner grant` writes
  # a group's access. Register checks the
  # runner user's side carefully — its gh login, what it can read of the
  # lock (HostReach) — "now rather than discovered by a red run"; this is
  # the same for the operator, whose login mints the registration tokens
  # and, at the org, reads and converges the runner groups. Without it the
  # first refusal was a 403 backtrace out of RunnerGroups, after sudo and
  # brew had already run.
  #
  # A precondition is a **probe** — the capability call itself — not a
  # comparison against the token's scope list: fine-grained PATs and
  # installation tokens report no scopes at all (gh and GhAuth both treat
  # that as "unknown, proceed"), and the call is the only truthful test.
  # The classic-token scope is the *fix*, not the check: it is what the
  # refusal names, and what the offered `gh auth refresh` requests.
  class OperatorAccess
    extend T::Sig

    # The login cannot do what the registration needs, and either no
    # terminal was there to offer the refresh or the refresh did not help.
    class RefusedError < RuntimeError; end

    # One thing the login must be able to do: the probe that proves it,
    # the words for its refusal (what register needs it for), and the
    # classic scope that grants it.
    class Precondition < T::Struct
      extend T::Sig

      # "read d3mlabs's runner groups" — the capability, as a verb phrase.
      const :capability, String
      # Why the verb needs it.
      const :purpose, String
      # The classic OAuth scope that grants it (`gh auth refresh -s`).
      const :scope, String
      # Raises RunnerRegistry::QueryError when the login is refused.
      const :probe, T.proc.void
      # The dev verb to re-run once the login can: `dev runner register`.
      const :verb, String

      # The one command that widens a classic login to this scope.
      #
      # @return [String]
      sig { returns(String) }
      def fix
        "gh auth refresh -h github.com -s #{scope}"
      end
    end

    # Runs `gh auth refresh` for a scope; true when it succeeded. gh does
    # the browser round-trip itself.
    Refresher = T.type_alias { T.proc.params(scope: String).returns(T::Boolean) }

    # The one way a login is widened by default: gh's own refresh, which
    # prompts and opens the browser itself; its exit status is the answer.
    DEFAULT_REFRESHER = T.let(
      ->(scope) { Kernel.system("gh", "auth", "refresh", "-h", "github.com", "-s", scope) == true },
      Refresher,
    )

    # @param registry [#group, #find] the GitHub boundary the probes go through
    # @param refresher [Proc] how a refresh is run (injectable for tests)
    sig do
      params(
        registry: T.untyped,
        refresher: Refresher,
      ).void
    end
    def initialize(registry:, refresher: DEFAULT_REFRESHER)
      @registry = registry
      @refresher = refresher
    end

    # Probe what a registration at `scope` needs of the operator's login;
    # refused, say so with the fix, offer the refresh at a terminal and
    # probe once more. The offer is a yes/no, no by default; with no
    # terminal to ask at it is not taken.
    #
    # @param scope [String] "owner" (org) or "owner/repo"
    # @param org [Boolean] whether the registration is org-scoped
    # @param ui [Dev::Ui] the refusal is noted on it, then the yes/no asked — nil (no terminal) is a no
    # @return [void]
    # @raise [RefusedError] when the login cannot, and a refresh did not or could not help
    sig { params(scope: String, org: T::Boolean, ui: Dev::Ui).void }
    def check!(scope:, org:, ui:)
      verify!(org ? org_precondition(scope) : repo_precondition(scope), ui: ui)
    end

    # Probe what `dev runner grant` needs of the operator's login — the
    # org's runner groups, whose repository access it writes — with the
    # same offer and refusal as `#check!`.
    #
    # @param org [String] the org holding the group
    # @param ui [Dev::Ui] the refusal is noted on it, then the yes/no asked — nil (no terminal) is a no
    # @return [void]
    # @raise [RefusedError] when the login cannot, and a refresh did not or could not help
    sig { params(org: String, ui: Dev::Ui).void }
    def check_group_access!(org:, ui:)
      verify!(group_access_precondition(org), ui: ui)
    end

    # Probe what `dev runner join` needs of the operator's login — the
    # fleet repo's runners, where the management slot enrolls (dev#1208)
    # — with the same offer and refusal as `#check!`.
    #
    # @param fleet [String] the fleet repo, "owner/repo"
    # @param ui [Dev::Ui] the refusal is noted on it, then the yes/no asked — nil (no terminal) is a no
    # @return [void]
    # @raise [RefusedError] when the login cannot, and a refresh did not or could not help
    sig { params(fleet: String, ui: Dev::Ui).void }
    def check_join!(fleet:, ui:)
      verify!(join_precondition(fleet), ui: ui)
    end

    private

    # A join: the fleet repo's runners, which only a repo admin lists —
    # the same admin who may mint the management slot's registration token.
    #
    # @param fleet [String]
    # @return [Precondition]
    sig { params(fleet: String).returns(Precondition) }
    def join_precondition(fleet)
      Precondition.new(
        capability: "read #{fleet}'s runners",
        purpose: "join enrolls the fleet's management slot there and mints its registration token (a repo admin's login)",
        scope: "repo",
        probe: -> { @registry.find(scope: fleet, name: "") },
        verb: "dev runner join",
      )
    end

    # Probe the precondition; refused, say so with the fix, offer the
    # refresh at a terminal and probe once more.
    #
    # @param precondition [Precondition]
    # @param ui [Dev::Ui]
    # @raise [RefusedError]
    sig { params(precondition: Precondition, ui: Dev::Ui).void }
    def verify!(precondition, ui:)
      refusal = refusal_of(precondition)
      return if refusal.nil?

      ui.note("{{x}} #{headline(precondition, refusal)}")
      if ui.confirm("Run `#{precondition.fix}` now?") && @refresher.call(precondition.scope)
        refusal = refusal_of(precondition)
        return if refusal.nil?
      end

      raise RefusedError, "#{headline(precondition, refusal)}\n  #{precondition.fix}\nthen re-run #{precondition.verb}."
    end

    # An org registration: the org's runner groups, which register lists,
    # creates and converges, with the registration tokens minted at the
    # same scope.
    #
    # @param org [String]
    # @return [Precondition]
    sig { params(org: String).returns(Precondition) }
    def org_precondition(org)
      Precondition.new(
        capability: "read #{org}'s runner groups",
        purpose: "register converges the slots' group there and mints the org's registration tokens (an org admin's login)",
        scope: "admin:org",
        probe: -> { @registry.group(org: org, name: "Default") },
        verb: "dev runner register",
      )
    end

    # A grant: the org's runner groups, whose repository access grant
    # reads and writes — the same probe as an org registration's, since
    # the capability is the same.
    #
    # @param org [String]
    # @return [Precondition]
    sig { params(org: String).returns(Precondition) }
    def group_access_precondition(org)
      Precondition.new(
        capability: "read #{org}'s runner groups",
        purpose: "grant writes which repositories may use a group there (an org admin's login)",
        scope: "admin:org",
        probe: -> { @registry.group(org: org, name: "Default") },
        verb: "dev runner grant",
      )
    end

    # Repo scope: the repo's runners, which only a repo admin lists — the
    # same admin who may mint its registration tokens.
    #
    # @param repo [String]
    # @return [Precondition]
    sig { params(repo: String).returns(Precondition) }
    def repo_precondition(repo)
      Precondition.new(
        capability: "read #{repo}'s runners",
        purpose: "register enrolls there and mints its registration tokens (a repo admin's login)",
        scope: "repo",
        probe: -> { @registry.find(scope: repo, name: "") },
        verb: "dev runner register",
      )
    end

    # GitHub's words when the probe is refused; nil when it passes.
    #
    # @param precondition [Precondition]
    # @return [String, nil]
    sig { params(precondition: Precondition).returns(T.nilable(String)) }
    def refusal_of(precondition)
      precondition.probe.call
      nil
    rescue RunnerRegistry::QueryError => e
      e.message
    end

    # @param precondition [Precondition]
    # @param refusal [String]
    # @return [String]
    sig { params(precondition: Precondition, refusal: String).returns(String) }
    def headline(precondition, refusal)
      "your gh login cannot #{precondition.capability} — #{precondition.purpose}. GitHub: #{refusal}"
    end
  end
end

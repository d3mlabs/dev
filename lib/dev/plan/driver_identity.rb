# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "../settings"
require_relative "issues"

module Dev
  module Plan
    # The identity a relay drives as (plans#139, *the driver is the
    # assignee*; *identity is declared, with the login as the laptop's
    # default*): a GitHub login that can be a plan's assignee — the
    # assignee a lead hands a plan to, the `driver` input every dispatch
    # carries, and what a pass records in its mark beside the requester,
    # so a node started by a relay that is not its driver can be seen.
    #
    # Where it comes from is `plan.driver` in dev's settings
    # (`DEV_PLAN_DRIVER`, the user file, the system file the deployment
    # installs): a fact of the machine and its token, never a checkout's.
    # Unset, the token stands in — a laptop's `gh` login is the identity
    # it already writes as; an App installation token (a job's) has no
    # user login, and a bot's (`github-actions[bot]`) cannot be assigned,
    # so both are refused naming the setting. The login is read once per
    # driver at start, through the GitHub client the driver writes with,
    # and cached nowhere.
    #
    # The same value names a node's driver (plans#139, *the driver is the
    # assignee*; dev#1295): the driving identity among an issue's
    # assignees is `among` — the org's build user when it is assigned,
    # since humans beside it are ownership and attribution, never
    # drivers; else the one assignee listed, a developer whose laptop
    # drives; an unassigned issue has none — and `Reach#driver_of`
    # inherits it down the tree.
    class DriverIdentity
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The identity cannot be a plan's assignee: a bot's login, declared
      # or the token's, or a token with no user login at all while
      # `plan.driver` is unset.
      class NotAssignableError < RuntimeError; end

      # What GitHub appends to every App's and bot's login.
      BOT_SUFFIX = "[bot]"
      # The org's build user (DECISIONS, dev#310): the one machine
      # identity a plan is handed to so the org's relays drive it — the
      # pools' `plan.driver`, and the login the board's `a` assigns. A
      # constant, not a setting: a deployment that drives as another
      # identity still hands work to the org's agent.
      BUILD_USER_LOGIN = "d3mlabs-buildhost"
      # What a surface says of a node nobody drives — no driving assignee
      # on it or any ancestor — where it would name the driver (`caption`):
      # the board's footer says it in these words.
      NO_DRIVER = "no driver"
      # What the driver column shows of a node nobody drives (plans#139,
      # *the driver is a column, not a state*): `graph`'s rows and the
      # board's carry the driver beside the state — a login, or this.
      NONE_CELL = "—"
      # Where the identity is declared, as a refusal names it.
      SETTING = T.let(
        "#{Dev::Settings::PLAN_DRIVER_KEY} (#{Dev::Settings::KNOWN_KEYS.fetch(Dev::Settings::PLAN_DRIVER_KEY)}, the user file, or the system file " \
          "the deployment installs)".freeze,
        String,
      )

      class << self
        extend T::Sig

        # The identity a driver drives as: the declared login, else the
        # token's — asked of GitHub only when nothing is declared, so a
        # laptop asks nothing it did not already ask for the requester,
        # and a job told its identity asks nothing at all.
        #
        # @param declared [String, nil] `plan.driver` as the settings resolve it; nil for unset
        # @yieldreturn [String] the token's login, as `gh api user` returns it
        # @return [DriverIdentity]
        # @raise [NotAssignableError] unset, and the token has no user login (an App installation's) or a bot's
        sig { params(declared: T.nilable(String), token_login: T.proc.returns(String)).returns(DriverIdentity) }
        def resolve(declared:, &token_login)
          return new(login: declared) if declared

          begin
            login = yield
          rescue Issues::Error => e
            raise NotAssignableError,
              "#{Dev::Settings::PLAN_DRIVER_KEY} is unset and the token has no user login to drive as (#{e.message}) — " \
              "an App installation's token cannot be a plan's assignee; set #{SETTING}."
          end
          new(login: login)
        end

        # The driving identity among an issue's assignees (plans#139, *the
        # driver is the assignee*): the build user when it is among them —
        # the humans beside it own the work and never drive it — else the
        # first assignee listed, the store's order being GitHub's and so
        # the same on every relay reading the issue; none when nobody is
        # assigned. A pure function of the store's facts: two relays agree
        # on a node's driver without asking each other.
        #
        # @param assignees [Array<String>] the issue's assignees, as the store lists them
        # @return [DriverIdentity, nil] nil for an unassigned issue
        # @raise [NotAssignableError] an assignee that is a bot's login — a
        #   store block written by hand, since GitHub assigns no bot
        sig { params(assignees: T::Array[String]).returns(T.nilable(DriverIdentity)) }
        def among(assignees)
          login = assignees.include?(BUILD_USER_LOGIN) ? BUILD_USER_LOGIN : assignees.first
          login && new(login: login)
        end

        # The driver column's cell for a node (plans#139, *the driver is
        # a column, not a state*): the driving login, or `—` for a node
        # nobody drives — one spelling for `graph`'s rows and the board's,
        # so a reader of either knows the other's.
        #
        # @param driver [DriverIdentity, nil] the node's driver, nil when nobody drives it
        # @return [String] the login, or NONE_CELL
        sig { params(driver: T.nilable(DriverIdentity)).returns(String) }
        def cell(driver)
          driver ? driver.login : NONE_CELL
        end

        # Whether a login is a machine's — the org's build user or a bot's
        # — as against a person's: what a node's requester is derived
        # apart from, and what is never asked for a review (dev#1298).
        #
        # @param login [String] a GitHub login
        # @return [Boolean]
        sig { params(login: String).returns(T::Boolean) }
        def machine?(login)
          login == BUILD_USER_LOGIN || login.end_with?(BOT_SUFFIX)
        end
      end

      # @return [String] the GitHub login
      sig { returns(String) }
      attr_reader :login

      # @param login [String] a GitHub login
      # @raise [NotAssignableError] a bot's login, which GitHub cannot assign
      sig { params(login: String).void }
      def initialize(login:)
        if login.end_with?(BOT_SUFFIX)
          raise NotAssignableError,
            "`#{login}` is a bot's login and cannot be a plan's assignee, so nothing can drive as it — " \
            "set #{SETTING} to the user the relay drives as."
        end

        @login = login
      end

      # @return [String] the login
      sig { returns(String) }
      def to_s
        login
      end

      # How a footer names whose a plan is (plans#139, *the driver is
      # the assignee*): the board's footer says it of the plan it
      # observes (dev#1300); the rows carry the login alone, in the
      # driver column (`cell`).
      #
      # @return [String] `driver <login>`
      sig { returns(String) }
      def caption
        "driver #{login}"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [login]
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "../lifecycle/git"
require_relative "driver_identity"
require_relative "requester"

module Dev
  module Plan
    # The commit at the head of a node's branch, as the rework derivation
    # reads it (dev#1338): whose it is, and whether a pass made it. A
    # pass commits as dev's own identity (`Dev::Lifecycle::Git::DEV_IDENTITY_ENV`)
    # and names its two roles in trailers (dev#1298): who asked for it,
    # `Requested by @<login>, @<login>`, and who drove it, `Driver
    # @<login>` — so a pass commit's author is the driver the trailer
    # names, the identity whose relay made it. A pass from before the
    # driver trailer named its requester alone, who was then its driver:
    # that trailer is read as the driver for one release. Any other
    # commit is a hand's: its author is the GitHub login of who made it,
    # or the name git recorded when GitHub knows no login. The store
    # reads the head commit with a 💥/❌ PR and hands it on the
    # `PullRequest`; `ReworkRule` asks it whether the branch is the
    # driver's to rework or taken.
    class HeadCommit
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The trailer a pass's commit names its requester in, each login mentioned.
      REQUESTER_TRAILER = "Requested by "
      # The trailer a pass's commit names its driver in (dev#1298).
      DRIVER_TRAILER = "Driver "
      DRIVER_PATTERN = /^#{Regexp.escape(DRIVER_TRAILER)}@(?<login>\S+)\s*$/
      # A requester trailer naming one login alone — a pass from before
      # the driver trailer, whose requester was its driver.
      REQUESTER_PATTERN = /^#{Regexp.escape(REQUESTER_TRAILER)}@(?<login>\S+)\s*$/
      # The author email every pass commits under.
      PASS_EMAIL = T.let(Dev::Lifecycle::Git::DEV_IDENTITY_ENV.fetch("GIT_AUTHOR_EMAIL"), String)

      # @return [String] who the commit is by: a pass's driver, or the hand's login or name
      sig { returns(String) }
      attr_reader :author

      # @param author [String]
      # @param pass [Boolean] whether a pass made the commit
      sig { params(author: String, pass: T::Boolean).void }
      def initialize(author:, pass:)
        @author = author
        @pass = pass
      end

      class << self
        extend T::Sig

        # The trailers a pass's commit carries: who asked, then who drove.
        #
        # @param requester [Requester] who the pass is for
        # @param driver [DriverIdentity] the identity the pass was driven as
        # @return [String] `Requested by @login, @login` over `Driver @login`
        sig { params(requester: Requester, driver: DriverIdentity).returns(String) }
        def trailer(requester:, driver:)
          "#{REQUESTER_TRAILER}#{requester.mention}\n#{DRIVER_TRAILER}@#{driver.login}"
        end

        # The head commit as GitHub's facts read: a commit under the pass
        # identity whose message names a driver — or, from before the
        # driver trailer, one requester — is that identity's pass; any
        # other is a hand's, by login when GitHub knows one.
        #
        # @param login [String, nil] the author's GitHub login, when GitHub matched the email to an account
        # @param name [String] the author's name as git recorded it
        # @param email [String] the author's email as git recorded it
        # @param message [String] the commit message
        # @return [HeadCommit]
        sig { params(login: T.nilable(String), name: String, email: String, message: String).returns(HeadCommit) }
        def of(login:, name:, email:, message:)
          driver = email == PASS_EMAIL ? message[DRIVER_PATTERN, :login] || message[REQUESTER_PATTERN, :login] : nil
          return new(author: driver, pass: true) if driver

          new(author: login || name, pass: false)
        end

        # @param hash [Hash] what `to_h` wrote
        # @return [HeadCommit]
        # @raise [KeyError] a key missing
        sig { params(hash: T::Hash[String, T.untyped]).returns(HeadCommit) }
        def from_h(hash)
          new(author: hash.fetch("author").to_s, pass: hash.fetch("pass") == true)
        end
      end

      # @return [Boolean] whether a pass made the commit
      sig { returns(T::Boolean) }
      def pass?
        @pass
      end

      # Whether the commit is a pass of the driver's: a pass commit made
      # as the driver's identity. A hand's commit is nobody's pass, the
      # requester's own included — a hand on the branch is a hand.
      #
      # @param identity [String] the driver's login
      # @return [Boolean]
      sig { params(identity: String).returns(T::Boolean) }
      def pass_by?(identity)
        pass? && author.casecmp?(identity)
      end

      # @return [Hash] `author`, `pass`
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        { "author" => author, "pass" => pass? }
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [author, pass?]
      end
    end
  end
end

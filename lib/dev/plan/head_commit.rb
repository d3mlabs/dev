# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "../lifecycle/git"

module Dev
  module Plan
    # The commit at the head of a node's branch, as the rework derivation
    # reads it (dev#1338): whose it is, and whether a pass made it. A
    # pass commits as dev's own identity (`Dev::Lifecycle::Git::DEV_IDENTITY_ENV`)
    # and names who asked for it in a trailer, `Requested by @<login>` —
    # so a pass commit's author is the login the trailer names. Any
    # other commit is a hand's: its author is the GitHub login of who
    # made it, or the name git recorded when GitHub knows no login.
    # The store reads the head commit with a 💥/❌ PR and hands it on the
    # `PullRequest`; `ReworkRule` asks it whether the branch is the
    # driver's to rework or taken.
    class HeadCommit
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The trailer a pass's commit names its requester in.
      TRAILER = "Requested by @"
      TRAILER_PATTERN = /^#{Regexp.escape(TRAILER)}(?<login>\S+)\s*$/
      # The author email every pass commits under.
      PASS_EMAIL = T.let(Dev::Lifecycle::Git::DEV_IDENTITY_ENV.fetch("GIT_AUTHOR_EMAIL"), String)

      # @return [String] who the commit is by: a pass's requester, or the hand's login or name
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

        # The trailer a pass's commit carries.
        #
        # @param requester [String] the login the pass runs for
        # @return [String] `Requested by @login`
        sig { params(requester: String).returns(String) }
        def trailer(requester)
          "#{TRAILER}#{requester}"
        end

        # The head commit as GitHub's facts read: a commit under the pass
        # identity whose message names a requester is that requester's
        # pass; any other is a hand's, by login when GitHub knows one.
        #
        # @param login [String, nil] the author's GitHub login, when GitHub matched the email to an account
        # @param name [String] the author's name as git recorded it
        # @param email [String] the author's email as git recorded it
        # @param message [String] the commit message
        # @return [HeadCommit]
        sig { params(login: T.nilable(String), name: String, email: String, message: String).returns(HeadCommit) }
        def of(login:, name:, email:, message:)
          requester = email == PASS_EMAIL ? message[TRAILER_PATTERN, :login] : nil
          return new(author: requester, pass: true) if requester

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

      # Whether the commit is a pass of the driver's: a pass commit the
      # driver's identity asked for. A hand's commit is nobody's pass,
      # the driver's requester included — a hand on the branch is a hand.
      #
      # @param identity [String] the driver's requester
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

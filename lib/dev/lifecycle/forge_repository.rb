# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "git"

module Dev
  module Lifecycle
    # The repository a checkout's releases live under on the forge:
    # `owner/repo`, read from the checkout's origin remote. The slug a
    # consumer's lock records for a gh dependency, and so the one its
    # install path carries.
    class ForgeRepository
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The checkout has no origin remote.
      class NoOriginError < RuntimeError; end

      # The origin remote is not a github.com URL.
      class NotOnTheForgeError < RuntimeError; end

      REMOTE = "origin"
      # https, ssh and scp-style spellings, with or without `.git`.
      URL_PATTERN = %r{github\.com[:/](?<owner>[^/]+)/(?<repo>[^/\s]+?)(?:\.git)?/?\z}

      # @return [String] "owner/repo"
      sig { returns(String) }
      attr_reader :slug

      # @param slug [String] "owner/repo"
      sig { params(slug: String).void }
      def initialize(slug:)
        @slug = slug
        freeze
      end

      class << self
        extend T::Sig

        # The repository of the checkout a Git runs in.
        #
        # @param git [Git]
        # @return [ForgeRepository]
        # @raise [NoOriginError]
        # @raise [NotOnTheForgeError]
        sig { params(git: Git).returns(ForgeRepository) }
        def of(git:)
          url = git.capture(["remote", "get-url", REMOTE]).strip
          match = URL_PATTERN.match(url)
          raise NotOnTheForgeError, "#{REMOTE} of #{git.root} is #{url}, not a github.com repository" unless match

          new(slug: "#{match[:owner]}/#{match[:repo]}")
        rescue Git::CommandFailedError
          raise NoOriginError, "#{git.root} has no #{REMOTE} remote — a release lives under the checkout's repository on the forge"
        end
      end

      sig { returns(String) }
      def to_s
        @slug
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@slug]
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The coordinate of a steam declaration: an app id and the branch whose
    # tip is served (`1690800`, `public`). The DSL constructs it from the
    # row's `app:` and `branch:`; SteamRepository reads it to pick the
    # branch's tip and rebuilds it from a pin's `app` and `branch` metadata.
    class SteamBranch
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The branch a declaration names when it names none.
      DEFAULT_BRANCH = "public"

      # @return [String] the Steam app id
      sig { returns(String) }
      attr_reader :app

      # @return [String] the branch name
      sig { returns(String) }
      attr_reader :branch

      # @param app [String] the Steam app id
      # @param branch [String] the branch name
      sig { params(app: String, branch: String).void }
      def initialize(app:, branch: DEFAULT_BRANCH)
        @app = app
        @branch = branch
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [app, branch]
      end
    end
  end
end

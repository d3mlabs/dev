# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The coordinate of a gh declaration: the GitHub repository whose tags
    # and releases are the universe, `owner/repo` as the API paths it. The
    # DSL constructs it from the slug a row names; GhRepository reads it
    # and rebuilds it from a pin's `repo` metadata.
    class RepoSlug
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [String] `owner/repo`
      sig { returns(String) }
      attr_reader :slug

      # @param slug [String] `owner/repo`
      sig { params(slug: String).void }
      def initialize(slug:)
        @slug = slug
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [slug]
      end
    end
  end
end

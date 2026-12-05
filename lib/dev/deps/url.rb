# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The coordinate of a url-shaped declaration (a cmake `url:`, the egs
    # BuildPatchTool zip): the one artifact the URL serves is the whole
    # universe. The DSL constructs it; UrlRepository reads it to download
    # and rebuilds it from a pin's `url` metadata.
    class Url
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [String] where the artifact is served from
      sig { returns(String) }
      attr_reader :url

      # @param url [String] where the artifact is served from
      sig { params(url: String).void }
      def initialize(url:)
        @url = url
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [url]
      end
    end
  end
end

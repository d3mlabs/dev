# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The coordinate of a git-backed (cmake) declaration: the remote whose
    # refs are the universe. The DSL constructs it from `repo:` (or the
    # `github:` shorthand); GitRepository reads it to list refs and
    # rebuilds it from a pin's `repo` metadata.
    class GitRemote
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [String] the remote URL as git takes it
      sig { returns(String) }
      attr_reader :url

      # @param url [String] the remote URL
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

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The coordinate of a brew (or cask, or ruby) declaration: the tap the
    # formula name is read in, `user/repo` as Homebrew names it. The DSL's
    # `tap:` option constructs it; BrewRepository reads it to scope
    # `brew info` and rebuilds it from a pin's `tap` metadata.
    class TapName
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [String] the tap as Homebrew names it, `user/repo`
      sig { returns(String) }
      attr_reader :name

      # @param name [String] `user/repo`
      sig { params(name: String).void }
      def initialize(name:)
        @name = name
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [name]
      end
    end
  end
end

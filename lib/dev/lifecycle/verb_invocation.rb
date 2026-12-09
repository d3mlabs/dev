# typed: strict
# frozen_string_literal: true

require_relative "artifact_fetch"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # A lifecycle verb as a remote host is told to run it: the words after
    # `dev`, with the build fully qualified so the host never falls back to
    # a default of its own, and where what the dispatch brings back lands
    # on this machine (`--fetch`, itself one of the words: the host runs
    # the same flag against its own dispatch). Native dispatch ignores the
    # landing; Remote runs the verb where the build's environment is.
    #
    # The words are what the generic workflow's `verbs` input carries and
    # what `docker exec dev …` takes, with the dispatch flags consumed so
    # the host never dispatches again. The container takes them as an
    # argv, any word whole; the workflow input is text the job word-splits
    # back into an argv, so a transport carrying the words as text asks
    # `assert_speakable!` before leaving — a word with the input's
    # delimiter or whitespace (`-ExecCmds="Automation RunTests"`) can
    # still run natively or in the container.
    class VerbInvocation
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A word the `verbs` input cannot carry whole.
      class UnspeakableWordError < ArgumentError; end

      # No verb at all.
      class EmptyInvocationError < ArgumentError; end

      # What the workflow splits the input on, and what shells split a word on.
      FORBIDDEN = /[,\s]/

      # @return [Array<String>] the verb and its arguments, as typed after `dev`
      sig { returns(T::Array[String]) }
      attr_reader :words

      # @return [ArtifactFetch, nil] what to bring back; nil for nothing
      sig { returns(T.nilable(ArtifactFetch)) }
      attr_reader :fetch

      # @param words [Array<String>]
      # @param fetch [ArtifactFetch, nil]
      # @raise [EmptyInvocationError]
      sig { params(words: T::Array[String], fetch: T.nilable(ArtifactFetch)).void }
      def initialize(words:, fetch: nil)
        raise EmptyInvocationError, "a verb invocation needs at least the verb" if words.empty?

        @words = T.let(words.dup.freeze, T::Array[String])
        @fetch = fetch
        freeze
      end

      # Refuse when a word cannot cross as text and come back the same
      # word: a transport that spells the invocation into the workflow's
      # `verbs` input asks this before anything leaves the machine.
      #
      # @return [void]
      # @raise [UnspeakableWordError]
      sig { void }
      def assert_speakable!
        unspeakable = @words.find { |word| word.empty? || FORBIDDEN.match?(word) }
        return if unspeakable.nil?

        raise UnspeakableWordError,
          "#{unspeakable.inspect} cannot cross to a remote host as one word (no commas, no whitespace, not empty)"
      end

      # @return [String] the verb's name
      sig { returns(String) }
      def verb
        T.must(@words.first)
      end

      # @return [String] the words as the `verbs` input spells one entry
      sig { returns(String) }
      def to_s
        @words.join(" ")
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@words, @fetch]
      end
    end
  end
end

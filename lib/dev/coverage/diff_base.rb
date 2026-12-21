# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Coverage
    # Where the patch starts: the ref the branch is judged against
    # (`origin/main`, `main`, or what `--base` named) and the commit the
    # diff is taken from. That commit is the merge-base of the ref and HEAD
    # when the history holds one — so the patch is the branch's own work,
    # whatever landed on main since — and the ref's own commit when it
    # does not: CI's shallow checkout of a pull request's merge commit,
    # whose parents are cut off, where main's tip is one of them and the
    # tree diff against it is exactly the pull request's changes.
    class DiffBase < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      SHORT_SHA_LENGTH = 12

      # @return [String] the ref as named
      const :ref, String
      # @return [String] the commit the diff starts from, its full sha
      const :commit, String
      # @return [Boolean] whether the commit is the ref's merge-base with
      #   HEAD (true) or the ref's own commit (false)
      const :merge_base, T::Boolean

      # @return [String] "origin/main (merge-base 3f2a1c9d8e7b)" or
      #   "origin/main (its tree: no merge-base with HEAD in this history)"
      sig { returns(String) }
      def to_s
        return "#{ref} (merge-base #{commit[0, SHORT_SHA_LENGTH]})" if merge_base

        "#{ref} (its tree: no merge-base with HEAD in this history)"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [ref, commit, merge_base]
      end
    end
  end
end

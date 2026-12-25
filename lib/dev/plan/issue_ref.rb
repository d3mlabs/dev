# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Plan
    # One GitHub issue, named as `owner/repo#n` — the form the plan header,
    # the sub-issue render and every cross-repo edge use. Parsed from what a
    # person types on the command line or writes in a plan: a bare number
    # (an issue of the repo the verb targets), `#n`, `repo#n` (a repo of the
    # same owner — how the org's plans name each other: `plans#104`,
    # `dev#1072`), `owner/repo#n`, or the issue's URL.
    class IssueRef
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The text is in none of the forms `parse` reads.
      class MalformedError < ArgumentError; end

      FORMS = "n, #n, repo#n, owner/repo#n, or https://github.com/owner/repo/issues/n"
      BARE = /\A#?(?<number>\d+)\z/
      SAME_OWNER = %r{\A(?<repo>[^/\s#]+)#(?<number>\d+)\z}
      QUALIFIED = %r{\A(?<owner_repo>[^/\s#]+/[^/\s#]+)#(?<number>\d+)\z}
      URL = %r{\Ahttps://github\.com/(?<owner_repo>[^/\s#]+/[^/\s#]+)/issues/(?<number>\d+)(?:[#?].*)?\z}
      ISSUE_FORMS = T.let([BARE, SAME_OWNER, QUALIFIED, URL].freeze, T::Array[Regexp])

      # The repo half of the grammar on its own — what a verb creating an
      # issue takes as `--repo`: the `repo` of `repo#n`, or `owner/repo`.
      REPO_FORMS = "repo or owner/repo"
      REPO = %r{\A[^/\s#]+\z}
      OWNER_REPO = %r{\A[^/\s#]+/[^/\s#]+\z}

      # @return [String] "owner/repo"
      sig { returns(String) }
      attr_reader :owner_repo

      # @return [Integer] the issue number
      sig { returns(Integer) }
      attr_reader :number

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      sig { params(owner_repo: String, number: Integer).void }
      def initialize(owner_repo:, number:)
        @owner_repo = owner_repo
        @number = number
      end

      class << self
        extend T::Sig

        # Read a ref as typed. A bare or `#`-prefixed number is an issue of
        # `default_repo`; `repo#n` is a repo of `default_org` — the org a
        # bare repo name expands under, as `dev clone <repo>` reads it — or
        # of `default_repo`'s owner when no org is set; the qualified and
        # URL forms carry their own repo (a URL's fragment or query, as a
        # browser copies it, is ignored).
        #
        # @param text [String] what was typed
        # @param default_repo [String] "owner/repo" a bare number belongs to
        # @param default_org [String, nil] the owner `repo#n` expands under
        # @return [IssueRef]
        # @raise [MalformedError] when the text is in none of the forms
        sig { params(text: String, default_repo: String, default_org: T.nilable(String)).returns(IssueRef) }
        def parse(text, default_repo:, default_org: nil)
          if (match = BARE.match(text))
            new(owner_repo: default_repo, number: Integer(T.must(match[:number])))
          elsif (match = SAME_OWNER.match(text))
            new(owner_repo: "#{owner_of(default_repo, default_org)}/#{T.must(match[:repo])}", number: Integer(T.must(match[:number])))
          elsif (match = QUALIFIED.match(text) || URL.match(text))
            new(owner_repo: T.must(match[:owner_repo]), number: Integer(T.must(match[:number])))
          else
            raise MalformedError, "#{text.inspect} is not an issue reference (#{FORMS})"
          end
        end

        # Whether the text is in one of the forms `parse` reads — how a verb
        # whose positional is a ref or a file path tells the two apart.
        #
        # @param text [String] what was typed
        # @return [Boolean]
        sig { params(text: String).returns(T::Boolean) }
        def ref?(text)
          ISSUE_FORMS.any? { |form| form.match?(text) }
        end

        # Read a repo as typed: `owner/repo` as given, or a bare `repo`
        # expanded under the owner `repo#n` expands under — `default_org`,
        # else `default_repo`'s owner.
        #
        # @param text [String] what was typed
        # @param default_repo [String] "owner/repo" whose owner a bare repo falls under without an org
        # @param default_org [String, nil] the owner a bare repo expands under
        # @return [String] "owner/repo"
        # @raise [MalformedError] when the text is in neither form
        sig { params(text: String, default_repo: String, default_org: T.nilable(String)).returns(String) }
        def parse_repo(text, default_repo:, default_org: nil)
          return text if OWNER_REPO.match?(text)
          return "#{owner_of(default_repo, default_org)}/#{text}" if REPO.match?(text)

          raise MalformedError, "#{text.inspect} is not a repository (#{REPO_FORMS})"
        end

        private

        # @param default_repo [String] "owner/repo"
        # @param default_org [String, nil]
        # @return [String] the owner a bare repo name expands under
        sig { params(default_repo: String, default_org: T.nilable(String)).returns(String) }
        def owner_of(default_repo, default_org)
          default_org || T.must(default_repo.split("/").first)
        end
      end

      # @return [String] "owner/repo#n"
      sig { returns(String) }
      def to_s
        "#{owner_repo}##{number}"
      end

      # @return [String] the issue's page
      sig { returns(String) }
      def url
        "https://github.com/#{owner_repo}/issues/#{number}"
      end

      # The ref as a plan of `from` would write it: `repo#n` under the same
      # owner (`plans#105` beside a d3mlabs plan), the full form otherwise.
      #
      # @param from [String] "owner/repo" the reader stands in
      # @return [String]
      sig { params(from: String).returns(String) }
      def relative_to(from)
        owner, repo = owner_repo.split("/", 2)
        owner == from.split("/").first ? "#{repo}##{number}" : to_s
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [owner_repo, number]
      end
    end
  end
end

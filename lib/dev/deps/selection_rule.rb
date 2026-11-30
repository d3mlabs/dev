# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "package_version"
require_relative "requirement"
require_relative "series_head"
require_relative "version_scheme"
require_relative "../value_equality"

module Dev
  module Deps
    # The rule by which a requirement is satisfied against a universe: a
    # range resolves among the **deployed** releases, an exact ask names
    # its release. On a universe that keeps series heads (a gh repo's
    # `v1`, `v2` tags, moved by `dev deploy gh`) a candidate is admitted
    # when its series has a head and it sits at or before that head; a
    # candidate of a series that keeps no pointer is not admitted; a
    # universe with no heads admits every candidate. The greatest admitted
    # version is the pick, whatever the range's spelling — `^1`, `>=1`,
    # `~1.2`, `>=1.4 <2` — so a lock and a `@v1` workflow read the same
    # pointer, a rollback that moves `v1` back reaches the next re-lock,
    # and a release cut but not deployed is reachable by name only.
    #
    # Two rules name the pick for the lock report: the pick is a series
    # `Head`, or it is the `Greatest` admitted version beside heads the ask
    # stopped short of (or none at all, on a derived channel). Both carry
    # the releases the heads passed over, so the report can say `1.4.0
    # cut, not deployed` where that is why a pin moved back or stayed.
    #
    # The rule owns both halves: `choose` gates and decides, answering the
    # pick with the rule that made it, and `explanation` accounts for it
    # in the lock report. The rule rides the pin to the report and is
    # never written to the lock: the lock records what was chosen, the
    # report why.
    #
    # Sealed, so a consumer cases on the variants and T.absurd the rest.
    class SelectionRule
      extend T::Sig
      extend T::Helpers
      abstract!
      sealed!

      # The heads admit none of the candidates: every release the range
      # covers is past its series' head, or of a series with no pointer.
      # The message names each, and the one spelling that reaches an
      # undeployed release.
      class NothingDeployedError < StandardError; end

      # The pick and the rule that made it.
      class Choice < T::Struct
        const :version, PackageVersion
        const :rule, SelectionRule
      end

      class << self
        extend T::Sig

        # The pick for one ask against one universe, with its rule.
        #
        # @param requirement [Requirement] the declaration's requirement; an
        #   exact one names a release and is not gated
        # @param scheme [VersionScheme, nil] the integration's semantics; nil
        #   on a channel whose address is the whole ask
        # @param heads [Array<SeriesHead>] the universe's heads, one per series
        #   the store keeps a pointer for
        # @param candidates [Array<PackageVersion>] the satisfying versions,
        #   one per distinct version string, non-empty
        # @return [Choice]
        # @raise [NothingDeployedError] when the heads admit none of the candidates
        sig do
          params(
            requirement: Requirement,
            scheme: T.nilable(VersionScheme),
            heads: T::Array[SeriesHead],
            candidates: T::Array[PackageVersion],
          ).returns(Choice)
        end
        def choose(requirement:, scheme:, heads:, candidates:)
          gate = Gate.new(scheme:, heads:)
          admitted, passed = requirement.is_a?(Requirement::Exact) ? [candidates, []] : candidates.partition { |candidate| gate.admits?(candidate) }
          raise NothingDeployedError, gate.refusal(passed) if admitted.empty?

          passed_over = passed.map(&:version)
          version = T.must((scheme ? scheme.sort(admitted) : admitted).last)
          head = heads.find { |candidate| candidate.version == version.version }
          rule = head ? Head.new(head:, passed_over:) : Greatest.new(beside: heads, passed_over:)
          Choice.new(version:, rule:)
        end
      end

      # What the heads admit: a candidate at or before its series' head.
      # Where the universe keeps no heads, or the scheme reads no series
      # off a version, nothing is gated.
      class Gate
        extend T::Sig

        # @param scheme [VersionScheme, nil]
        # @param heads [Array<SeriesHead>]
        sig { params(scheme: T.nilable(VersionScheme), heads: T::Array[SeriesHead]).void }
        def initialize(scheme:, heads:)
          @scheme = scheme
          @heads = T.let(heads.to_h { |head| [head.series, head] }, T::Hash[Lifecycle::Series, SeriesHead])
        end

        # @param candidate [PackageVersion]
        # @return [Boolean]
        sig { params(candidate: PackageVersion).returns(T::Boolean) }
        def admits?(candidate)
          series = series_of(candidate)
          return true if series.nil?

          head = @heads[series]
          return false if head.nil?
          return true if head.version == candidate.version

          ordered = T.must(@scheme).sort([candidate, PackageVersion.new(version: head.version, source: head.version)])
          T.must(ordered.last).version == head.version
        end

        # @param passed [Array<PackageVersion>] the candidates the gate refused, non-empty
        # @return [String] each named with the head it is past, and the remedy
        sig { params(passed: T::Array[PackageVersion]).returns(String) }
        def refusal(passed)
          # A candidate is refused only by a head, and a head is read only
          # through a scheme: both are there.
          scheme = T.must(@scheme)
          by_series = passed.group_by { |candidate| T.must(series_of(candidate)) }
          clauses = by_series.map do |series, versions|
            names = versions.map(&:version).join(", ")
            verb = versions.size == 1 ? "is" : "are"
            head = @heads[series]
            head ? "#{names} #{verb} cut past #{head}" : "#{names} #{verb} cut and #{series} keeps no pointer"
          end
          newest = T.must(scheme.sort(passed).last).version
          "#{clauses.join(", ")} — a range resolves among deployed releases; name it (tag: #{newest.inspect}) or wait for its deploy"
        end

        private

        # @param candidate [PackageVersion]
        # @return [Lifecycle::Series, nil] nil where nothing gates the candidate
        sig { params(candidate: PackageVersion).returns(T.nilable(Lifecycle::Series)) }
        def series_of(candidate)
          return nil if @heads.empty? || @scheme.nil?

          @scheme.series_of(candidate.version)
        end
      end

      # The pin is a series head: what the store's pointer for the newest
      # series the requirement reaches names.
      class Head < SelectionRule
        extend T::Sig
        include Dev::ValueEquality::Derived

        # @return [SeriesHead] the head the pin is
        sig { returns(SeriesHead) }
        attr_reader :head

        # @param head [SeriesHead]
        # @param passed_over [Array<String>] the releases the heads passed over
        sig { params(head: SeriesHead, passed_over: T::Array[String]).void }
        def initialize(head:, passed_over: [])
          @head = head
          @passed_over = T.let(passed_over.freeze, T::Array[String])
          freeze
        end

        # @return [Array<String>]
        sig { override.returns(T::Array[String]) }
        attr_reader :passed_over

        # @return [String] `series head v1 → v1.3.0`
        sig { override.returns(String) }
        def to_s
          "series head #{head}"
        end

        # @return [String] a head is always worth saying
        sig { override.returns(T.nilable(String)) }
        def explanation
          with_passed_over(to_s)
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [head, passed_over]
        end
      end

      # The pin is the greatest admitted version: no head names it.
      class Greatest < SelectionRule
        extend T::Sig
        include Dev::ValueEquality::Derived

        # @return [Array<SeriesHead>] the heads the universe kept, which the
        #   ask stopped short of; empty on a derived channel
        sig { returns(T::Array[SeriesHead]) }
        attr_reader :beside

        # @param beside [Array<SeriesHead>]
        # @param passed_over [Array<String>] the releases the heads passed over
        sig { params(beside: T::Array[SeriesHead], passed_over: T::Array[String]).void }
        def initialize(beside:, passed_over: [])
          @beside = T.let(beside.freeze, T::Array[SeriesHead])
          @passed_over = T.let(passed_over.freeze, T::Array[String])
          freeze
        end

        # @return [Array<String>]
        sig { override.returns(T::Array[String]) }
        attr_reader :passed_over

        # @return [String]
        sig { override.returns(String) }
        def to_s
          "greatest satisfying"
        end

        # @return [String, nil] worth saying beside heads the ask did not
        #   reach or releases they passed over; nil where the greatest was
        #   the only rule there was
        sig { override.returns(T.nilable(String)) }
        def explanation
          beside.empty? && passed_over.empty? ? nil : with_passed_over(to_s)
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [beside, passed_over]
        end
      end

      # The releases the heads passed over, as the universe spells them.
      #
      # @return [Array<String>]
      sig { abstract.returns(T::Array[String]) }
      def passed_over; end

      # @return [String] the rule, named
      sig { abstract.returns(String) }
      def to_s; end

      # @return [String, nil] the rule's account of itself for the lock
      #   report; nil when no other rule could have applied
      sig { abstract.returns(T.nilable(String)) }
      def explanation; end

      private

      # @param account [String] the rule's name
      # @return [String] the account, with the passed-over releases when there are any
      sig { params(account: String).returns(String) }
      def with_passed_over(account)
        passed_over.empty? ? account : "#{account}; #{passed_over.join(", ")} cut, not deployed"
      end
    end
  end
end

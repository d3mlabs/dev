# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/file_selection"
require_relative "../value_equality"

module Dev
  module Coverage
    # One coverage report and the paths it speaks for: the report's path,
    # relative to the repository root, and the selection of changed files
    # it judges — a Lifecycle::FileSelection, the gitignore-syntax grammar
    # an archive's `files:` uses, so `lib/` covers the directory and `!`
    # takes paths back out. A repo with one suite has the default scope:
    # the report `dev test` writes, over everything.
    class ReportScope
      extend T::Sig
      include Dev::ValueEquality::Derived

      DEFAULT_REPORT = T.let(Pathname("coverage/lcov.info").freeze, Pathname)

      class << self
        extend T::Sig

        # The one scope of a repo that declares none: DEFAULT_REPORT over
        # every path.
        #
        # @return [ReportScope]
        sig { returns(ReportScope) }
        def default
          new(report: DEFAULT_REPORT, selection: Lifecycle::FileSelection.all)
        end
      end

      # @return [Pathname] the report, relative to the repository root
      sig { returns(Pathname) }
      attr_reader :report

      # @return [Lifecycle::FileSelection] the paths the report judges
      sig { returns(Lifecycle::FileSelection) }
      attr_reader :selection

      # @param report [Pathname] relative to the repository root
      # @param selection [Lifecycle::FileSelection]
      sig { params(report: Pathname, selection: Lifecycle::FileSelection).void }
      def initialize(report:, selection:)
        @report = report
        @selection = selection
      end

      # Whether a changed file is this report's to judge.
      #
      # @param path [Pathname] relative to the repository root
      # @return [Boolean]
      sig { params(path: Pathname).returns(T::Boolean) }
      def covers?(path)
        @selection.included?(path)
      end

      # @return [String] the report, with its patterns when it has any:
      #   "build/lcov.info (src/ include/)"
      sig { returns(String) }
      def to_s
        return report.to_s if @selection.whole?

        "#{report} (#{@selection.patterns.join(" ")})"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [report, selection]
      end
    end
  end
end

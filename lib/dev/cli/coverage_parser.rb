# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/coverage"
require "dev/lifecycle/file_selection"

module Dev
  module Cli
    # Parses the dev.yml top-level `coverage:` key into the project's
    # Dev::Coverage::Declaration — the dev.yml boundary for the coverage
    # gate. Absent, the project has the default: the one report `dev test`
    # writes, over everything. `false` says the project has no report, and
    # `dev coverage` passes with a note. A mapping with `reports:` lists
    # each report with the paths it covers, for a repo with several suites:
    #
    #   coverage:
    #     reports:
    #       - path: coverage/lcov.info
    #         covers: [lib/, test/]
    #       - path: build/coverage/lcov.info
    #         covers: [src/, include/]
    #
    # `path:` is relative to the repository root; `covers:` is a list in
    # the gitignore syntax of an archive's `files:`, and omitted covers
    # everything. Any other shape or key is refused with the fix named:
    # `true` (the default, spelled) included, since a key that means
    # nothing invites a reader to guess.
    #
    # Stateless: reusable across manifests, inputs arrive as method arguments.
    class CoverageParser
      extend T::Sig

      # `coverage:` holding something other than `false` or a mapping with
      # `reports:`.
      class InvalidCoverageError < ArgumentError; end

      # A key that is not `reports`, or on a report not `path`/`covers`.
      class UnknownCoverageKeyError < ArgumentError; end

      # `reports:` not a non-empty list of mappings, or a report without a
      # relative `path:` or with a `covers:` that is not a list of patterns.
      class InvalidReportError < ArgumentError; end

      KEY = "coverage"
      REPORTS_KEY = "reports"
      PATH_KEY = "path"
      COVERS_KEY = "covers"
      REPORT_KEYS = T.let([PATH_KEY, COVERS_KEY].freeze, T::Array[String])
      SHAPE = T.let(
        "`#{KEY}: false`, or `#{KEY}: { #{REPORTS_KEY}: [{ #{PATH_KEY}: <report>, #{COVERS_KEY}: [<pattern>…] }] }`".freeze,
        String,
      )

      # @param raw [Object, nil] the `coverage` value as YAML delivered it
      # @return [Dev::Coverage::Declaration]
      # @raise [InvalidCoverageError]
      # @raise [UnknownCoverageKeyError]
      # @raise [InvalidReportError]
      # @raise [Lifecycle::FilePattern::InvalidFilePatternError] a `covers:` pattern with nothing to match
      sig { params(raw: T.untyped).returns(Dev::Coverage::Declaration) }
      def parse(raw)
        return Dev::Coverage::Declaration::DEFAULT if raw.nil?
        return Dev::Coverage::Declaration::NONE if raw == false
        unless raw.is_a?(Hash)
          raise InvalidCoverageError,
            "dev.yml `#{KEY}:` is #{raw.inspect}; it is #{SHAPE}" \
              "#{" — the default, so delete the key" if raw == true}"
        end

        unknown = raw.keys.map(&:to_s) - [REPORTS_KEY]
        unless unknown.empty?
          raise UnknownCoverageKeyError,
            "dev.yml `#{KEY}:` declares #{unknown.map { |key| "`#{key}:`" }.join(", ")}; it is #{SHAPE}"
        end

        reports = raw[REPORTS_KEY]
        unless reports.is_a?(Array) && reports.any?
          raise InvalidReportError,
            "dev.yml `#{KEY}: #{REPORTS_KEY}:` is #{reports.inspect}; it lists each report with the paths it covers " \
              "(`- { #{PATH_KEY}: coverage/lcov.info, #{COVERS_KEY}: [lib/] }`) — or declare `#{KEY}: false` to have none"
        end

        Dev::Coverage::Declaration.new(scopes: reports.each_with_index.map { |entry, index| parse_report(entry, index) })
      end

      private

      # @param entry [Object] one `reports:` item as YAML delivered it
      # @param index [Integer] its position, for the message
      # @return [Dev::Coverage::ReportScope]
      # @raise [UnknownCoverageKeyError]
      # @raise [InvalidReportError]
      sig { params(entry: T.untyped, index: Integer).returns(Dev::Coverage::ReportScope) }
      def parse_report(entry, index)
        where = "dev.yml `#{KEY}: #{REPORTS_KEY}:` entry #{index + 1}"
        raise InvalidReportError, "#{where} is #{entry.inspect}; a report is `{ #{PATH_KEY}: <report>, #{COVERS_KEY}: [<pattern>…] }`" unless entry.is_a?(Hash)

        unknown = entry.keys.map(&:to_s) - REPORT_KEYS
        unless unknown.empty?
          raise UnknownCoverageKeyError,
            "#{where} declares #{unknown.map { |key| "`#{key}:`" }.join(", ")}; a report declares only " \
              "`#{PATH_KEY}:` and `#{COVERS_KEY}:`"
        end

        Dev::Coverage::ReportScope.new(
          report: parse_path(entry[PATH_KEY], where:),
          selection: Lifecycle::FileSelection.parse(parse_covers(entry.fetch(COVERS_KEY, []), where:)),
        )
      end

      # @param raw [Object, nil] the `path:` value
      # @param where [String] the entry, for the message
      # @return [Pathname] relative to the repository root
      # @raise [InvalidReportError]
      sig { params(raw: T.untyped, where: String).returns(Pathname) }
      def parse_path(raw, where:)
        unless raw.is_a?(String) && !raw.strip.empty?
          raise InvalidReportError, "#{where} needs `#{PATH_KEY}:`, the report's path relative to the repository root, got #{raw.inspect}"
        end

        path = Pathname(raw.strip)
        raise InvalidReportError, "#{where}: `#{PATH_KEY}: #{raw}` is absolute; a report's path is relative to the repository root" if path.absolute?

        path
      end

      # @param raw [Object] the `covers:` value, `[]` when omitted
      # @param where [String] the entry, for the message
      # @return [Array<String>] the patterns as written
      # @raise [InvalidReportError]
      sig { params(raw: T.untyped, where: String).returns(T::Array[String]) }
      def parse_covers(raw, where:)
        return raw if raw.is_a?(Array) && raw.all?(String)

        raise InvalidReportError,
          "#{where}: `#{COVERS_KEY}:` is #{raw.inspect}; it is a list of path patterns in gitignore syntax (`[lib/, src/**/*.cpp]`)"
      end
    end
  end
end

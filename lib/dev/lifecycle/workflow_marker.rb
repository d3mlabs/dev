# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Lifecycle
    # The first line of a workflow file a package ships as an adopter's
    # tree carries it (plans#131): which package it came from, which
    # version of that package it was rendered from, and which command
    # refreshes it — so a reader needs no lock to know what the file is,
    # and the command that rewrites it is named where the file is read.
    # One grammar for every carried caller, dev's own (the version the
    # running dev carries) or a dependency's (the version its lock entry
    # carries):
    #
    #   # carried from dev 0.9.56 — do not hand-edit; run `dev plan init` to refresh
    #
    # A copy whose first line is not this marker is the repo's own — never
    # written, refused or reported.
    class WorkflowMarker
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The line as written, and as read back: the package and the version
      # are one word each (`ai-flow`, `1.2.14`), the command anything up to
      # its closing backtick.
      PATTERN = /\A# carried from (?<package>\S+) (?<version>\S+) — do not hand-edit; run `(?<refresh>[^`]+)` to refresh\z/

      # The line dev wrote before the marker named a version (`# mirrored
      # from dev share/workflows/<file> — …`), read one release as dev's so
      # a copy carrying it refreshes rather than reads as the repo's. It
      # names no version; the command it names is still the one that
      # refreshes the copy.
      LEGACY_PATTERN = /\A# mirrored from dev \S+ — do not hand-edit; run `(?<refresh>[^`]+)` to update\z/
      # The one package the legacy line ever stood for.
      LEGACY_PACKAGE = "dev"

      class << self
        extend T::Sig

        # Read a first line back.
        #
        # @param line [String] a file's first line, without its newline
        # @return [WorkflowMarker, nil] the marker the line is, or nil when
        #   the line is not one — a repo-owned file's, or the legacy line
        sig { params(line: String).returns(T.nilable(WorkflowMarker)) }
        def parse(line)
          match = PATTERN.match(line)
          return nil unless match

          new(package: T.must(match[:package]), version: T.must(match[:version]), refresh: T.must(match[:refresh]))
        end
      end

      # @return [String] the package the file came from (`dev`, `ai-flow`)
      sig { returns(String) }
      attr_reader :package

      # @return [String] the package's version the file was rendered from
      sig { returns(String) }
      attr_reader :version

      # @return [String] the command that refreshes the copy (`dev plan init`, `dev deps update`)
      sig { returns(String) }
      attr_reader :refresh

      # @param package [String] the package the file came from
      # @param version [String] the version it was rendered from, as the package's lock entry or `Dev::VERSION` spells it
      # @param refresh [String] the command that refreshes the copy
      sig { params(package: String, version: String, refresh: String).void }
      def initialize(package:, version:, refresh:)
        @package = package
        @version = version
        @refresh = refresh
      end

      # @return [String] the first line, without its newline
      sig { returns(String) }
      def line
        "# carried from #{@package} #{@version} — do not hand-edit; run `#{@refresh}` to refresh"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@package, @version, @refresh]
      end
    end
  end
end

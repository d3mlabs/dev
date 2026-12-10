# typed: strict
# frozen_string_literal: true

require "pathname"
require "uri"
require_relative "../value_equality"

module Dev
  module Deps
    # One formula file in a Homebrew tap (`Formula/<name>.rb`), read and
    # rewritten for what a release changes in it. Its **stable spec** —
    # Homebrew's name for the default `url` and `sha256` pair the formula
    # builds from. And its **regions**, each the lines between an opening
    # marker and the `# dev:end` after it, which the brew publisher
    # renders from the archive and its release entry: `# dev:deps` (the
    # `depends_on` edges, from what the build installs), `# dev:resources`
    # (the vendored gems, from the same) and `# dev:install` (the install,
    # from the archive). A formula opts into each region by carrying its
    # markers; the author keeps what is around them (a caveat, a test, a
    # `uses_from_macos`) and dev keeps what describes the build.
    # Everything else in the file is the formula author's and is left
    # byte for byte.
    #
    # The stable spec is located by shape, not by what the url says: the
    # first `url "…"` line of the file and the `sha256 "…"` that follows
    # it before any other `url` — which is where Homebrew's style puts
    # it, and which keeps a vendored resource's `sha256` out of reach. A
    # release that moves a formula from one url scheme to another (a
    # source tarball to a release asset) is the same rewrite as a version
    # bump; the earlier `bin/release.rb` anchored on the old url's shape
    # and could only bump in place.
    #
    # Files are read and written as UTF-8 explicitly: a formula may carry
    # non-ASCII bytes (an em dash in a comment), and under a non-UTF-8
    # locale Ruby's default external encoding would make the rewrite fail
    # on them.
    class FormulaFile
      extend T::Sig

      # The file carries no `url`/`sha256` pair where a stable spec should be.
      class NoStableSpecError < RuntimeError; end

      # A region was written to a formula that has no markers to hold it.
      class NoRegionError < RuntimeError; end

      # An opening marker with no `# dev:end` after it.
      class UnterminatedRegionError < RuntimeError; end

      # The regions dev renders, each named by its opening marker's word.
      class Region < T::Enum
        extend T::Sig

        enums do
          Deps = new("deps")
          Resources = new("resources")
          Install = new("install")
        end

        # @return [String] the opening marker, a comment on a line of its own
        sig { returns(String) }
        def open_marker
          "# dev:#{serialize}"
        end

        # @return [Regexp] the opening marker's line, its indent captured
        sig { returns(Regexp) }
        def open_line
          /\A(?<indent>\s*)#{Regexp.escape(open_marker)}\s*\z/
        end
      end

      # The stable spec of a formula: what it downloads and what the
      # download must hash to.
      class StableSpec < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :url, URI::Generic
        const :sha256, String

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [url, sha256]
        end

        sig { returns(String) }
        def to_s
          "#{url} (#{sha256})"
        end
      end

      EXTENSION = ".rb"
      URL_LINE = /\A(?<lead>\s*url\s+")(?<url>[^"]+)(?<tail>".*)\z/
      SHA256_LINE = /\A(?<lead>\s*sha256\s+")(?<sha256>[0-9a-f]+)(?<tail>".*)\z/
      # `depends_on "name"` / `depends_on "tap/name" => :build`: the name
      # is the quoted word, tap-qualified or not.
      DEPENDS_ON_LINE = /\A\s*depends_on\s+"(?<name>[^"]+)"/
      # Every region's closing marker: a comment on a line of its own.
      CLOSE_MARKER = "# dev:end"
      CLOSE_LINE = /\A\s*#{Regexp.escape(CLOSE_MARKER)}\s*\z/

      # @return [Pathname]
      sig { returns(Pathname) }
      attr_reader :path

      # @param path [Pathname] the formula file
      sig { params(path: Pathname).void }
      def initialize(path:)
        @path = path
      end

      # The formula's name: the file's, without the extension.
      #
      # @return [String]
      sig { returns(String) }
      def name
        @path.basename(EXTENSION).to_s
      end

      # @return [Boolean] whether the tap carries the file
      sig { returns(T::Boolean) }
      def exist?
        @path.file?
      end

      # The formulas this one depends on, as brew resolves a `depends_on`:
      # the formula's own name, the tap prefix dropped — in file order,
      # `on_macos` and other blocks included. What the publisher reads to
      # name only the roots in its upgrade line.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def dependencies
        read_lines.filter_map { |line| DEPENDS_ON_LINE.match(line)&.[](:name)&.split("/")&.last }
      end

      # The stable spec as the file carries it now.
      #
      # @return [StableSpec]
      # @raise [NoStableSpecError]
      sig { returns(StableSpec) }
      def stable_spec
        lines = read_lines
        url_index, sha256_index = locate(lines)
        url = T.must(URL_LINE.match(T.must(lines[url_index])))[:url].to_s
        sha256 = T.must(SHA256_LINE.match(T.must(lines[sha256_index])))[:sha256].to_s
        StableSpec.new(url: URI.parse(url), sha256:)
      end

      # Rewrite the stable spec in place, the two lines' own indentation
      # and the rest of the file kept.
      #
      # @param spec [StableSpec]
      # @return [void]
      # @raise [NoStableSpecError]
      sig { params(spec: StableSpec).void }
      def write_stable_spec(spec)
        text = @path.read(encoding: "UTF-8")
        lines = text.lines(chomp: true)
        url_index, sha256_index = locate(lines)
        lines[url_index] = T.must(lines[url_index]).sub(URL_LINE) { "#{$~[:lead]}#{spec.url}#{$~[:tail]}" }
        lines[sha256_index] = T.must(lines[sha256_index]).sub(SHA256_LINE) { "#{$~[:lead]}#{spec.sha256}#{$~[:tail]}" }
        @path.write(lines.join("\n") + (text.end_with?("\n") ? "\n" : ""), encoding: "UTF-8")
      end

      # Write the file whole — a formula the tap had none of, authored
      # by the publisher. The `Formula/` directory is made as needed.
      #
      # @param text [String] the file
      # @return [void]
      sig { params(text: String).void }
      def write(text)
        @path.dirname.mkpath
        @path.write(text, encoding: "UTF-8")
      end

      # A region's lines, dedented by its opening marker's indent; nil
      # when the formula carries no markers for it — that part of the
      # formula is the author's.
      #
      # @param region [Region]
      # @return [Array<String>, nil]
      # @raise [UnterminatedRegionError]
      sig { params(region: Region).returns(T.nilable(T::Array[String])) }
      def region(region)
        lines = read_lines
        bounds = locate_region(lines, region)
        return nil if bounds.nil?

        open_index, close_index, indent = bounds
        T.must(lines[(open_index + 1)...close_index]).map { |line| line.delete_prefix(indent) }
      end

      # Replace a region's lines, each at the opening marker's indent; the
      # markers and the rest of the file stay.
      #
      # @param region [Region]
      # @param lines [Array<String>] unindented
      # @return [void]
      # @raise [NoRegionError]
      # @raise [UnterminatedRegionError]
      sig { params(region: Region, lines: T::Array[String]).void }
      def write_region(region, lines)
        text = @path.read(encoding: "UTF-8")
        file_lines = text.lines(chomp: true)
        bounds = locate_region(file_lines, region)
        if bounds.nil?
          raise NoRegionError,
            "#{@path}: no #{region.serialize} region — to have `dev deploy brew` render it, put `#{region.open_marker}` and " \
              "`#{CLOSE_MARKER}` on lines of their own#{region == Region::Install ? " inside `def install`" : ""}"
        end

        open_index, close_index, indent = bounds
        file_lines[(open_index + 1)...close_index] = lines.map { |line| line.empty? ? line : "#{indent}#{line}" }
        @path.write(file_lines.join("\n") + (text.end_with?("\n") ? "\n" : ""), encoding: "UTF-8")
      end

      private

      # The indices of a region's two markers and the opening one's
      # indent; nil when there is no opening marker.
      #
      # @param lines [Array<String>] without their endings
      # @param region [Region]
      # @return [Array(Integer, Integer, String), nil]
      # @raise [UnterminatedRegionError]
      sig { params(lines: T::Array[String], region: Region).returns(T.nilable([Integer, Integer, String])) }
      def locate_region(lines, region)
        open_line = region.open_line
        open_index = lines.index { |line| open_line.match?(line) }
        return nil if open_index.nil?

        offset = T.must(lines[(open_index + 1)..]).index { |line| CLOSE_LINE.match?(line) }
        if offset.nil?
          raise UnterminatedRegionError,
            "#{@path}: the `#{region.open_marker}` on line #{open_index + 1} has no `#{CLOSE_MARKER}` after it"
        end

        indent = T.must(open_line.match(T.must(lines[open_index])))[:indent].to_s
        [open_index, open_index + 1 + offset, indent]
      end

      # @return [Array<String>] the file's lines, without their endings
      sig { returns(T::Array[String]) }
      def read_lines
        @path.read(encoding: "UTF-8").lines(chomp: true)
      end

      # The indices of the stable spec's two lines: the first `url`, and
      # the first `sha256` after it with no other `url` between.
      #
      # @param lines [Array<String>] without their endings
      # @return [Array(Integer, Integer)]
      # @raise [NoStableSpecError]
      sig { params(lines: T::Array[String]).returns([Integer, Integer]) }
      def locate(lines)
        url_index = lines.index { |line| URL_LINE.match?(line) }
        raise NoStableSpecError, "#{@path}: no `url \"…\"` line — the formula has no stable spec to point at a release" if url_index.nil?

        after = T.must(lines[(url_index + 1)..])
        offset = after.index { |line| SHA256_LINE.match?(line) || URL_LINE.match?(line) }
        if offset.nil? || !SHA256_LINE.match?(T.must(after[offset]))
          raise NoStableSpecError, "#{@path}: the `url` on line #{url_index + 1} has no `sha256 \"…\"` after it"
        end

        [url_index, url_index + 1 + offset]
      end
    end
  end
end

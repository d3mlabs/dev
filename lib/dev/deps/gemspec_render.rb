# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "gem_scheme"
require_relative "gem_target"
require_relative "gemspec_seeds"
require_relative "scoped_declaration"

module Dev
  module Deps
    # The gemspec of a gem target, as `dev deps update` writes it (dev#941).
    #
    # Two regions are dev's, marked `# dev:dependencies` … `# dev:end` and
    # `# dev:files` … `# dev:end`: one `add_dependency` per bundler row of
    # the target's groups, with the requirement as dependencies.rb states
    # it (the gemspec states the range; the lock states the point), and
    # `files` as the target's `files:` selection restated in fnmatch's
    # terms and evaluated over the gem's root when the gemspec loads — so
    # a file added under `lib/` ships without a relock, and `gem build`
    # over a release's stage sees what the stage holds. A gemspec on disk
    # keeps everything else; one without both regions is refused naming
    # the markers to add. A gem without a gemspec gets one authored whole:
    # the regions, the once-written lines (`version` from the project's one
    # `VERSION`, `require_paths`, `bindir`/`executables` over `exe/`), and
    # the identity lines seeded from the repository (GemspecSeeds) and the
    # Ruby pin's major.minor as `required_ruby_version`'s floor — the
    # author's to edit from there.
    class GemspecRender
      extend T::Sig

      # A gemspec on disk without a `# dev:dependencies` or `# dev:files`
      # region closed by `# dev:end`.
      class MissingMarkersError < RuntimeError; end

      MARKER_PREFIX = "# dev:"
      END_MARKER = "# dev:end"
      DEPENDENCIES_MARKER = "# dev:dependencies"
      FILES_MARKER = "# dev:files"
      # The block variable an authored gemspec uses, and the one assumed
      # when a gemspec on disk does not read as `Gem::Specification.new do |x|`.
      RECEIVER = "s"
      RECEIVER_PATTERN = /Gem::Specification\.new\s*(?:do|\{)\s*\|(\w+)\|/
      MARKER_LINE = /\A(?<indent>[ \t]*)(?<marker>#{Regexp.escape(MARKER_PREFIX)}\w+)[ \t]*\z/
      INDENT = "  "
      VERSION_FILE = "VERSION"
      REQUIRE_PATHS = ["lib"].freeze
      BINDIR = "exe"

      # @param scheme [GemScheme] what writes a requirement in rubygems' terms
      sig { params(scheme: GemScheme).void }
      def initialize(scheme: GemScheme.new)
        @scheme = scheme
      end

      # The gemspec's text: +existing+ with its regions rewritten, or one
      # authored whole when there is none.
      #
      # @param gem [GemTarget]
      # @param declarations [Array<ScopedDeclaration>] the manifest's bundler declarations
      # @param ruby_floor [String, nil] the pinned Ruby's major.minor; nil writes no `required_ruby_version`
      # @param seeds [GemspecSeeds] the identity lines' starting values
      # @param existing [String, nil] the gemspec on disk, or nil
      # @return [String]
      # @raise [MissingMarkersError]
      sig do
        params(
          gem: GemTarget, declarations: T::Array[ScopedDeclaration], ruby_floor: T.nilable(String),
          seeds: GemspecSeeds, existing: T.nilable(String),
        ).returns(String)
      end
      def render(gem, declarations:, ruby_floor:, seeds:, existing:)
        rows = declarations.select { |decl| decl.integration == :bundler && gem.groups.include?(decl.scope.group) }
        return authored(gem, rows, ruby_floor:, seeds:) if existing.nil?

        receiver = existing[RECEIVER_PATTERN, 1] || RECEIVER
        text = replace_region(existing, DEPENDENCIES_MARKER, dependencies(rows, receiver), gem)
        replace_region(text, FILES_MARKER, files(gem.files, receiver), gem)
      end

      private

      # @param gem [GemTarget]
      # @param rows [Array<ScopedDeclaration>] the gem's runtime rows
      # @param ruby_floor [String, nil]
      # @param seeds [GemspecSeeds]
      # @return [String]
      sig { params(gem: GemTarget, rows: T::Array[ScopedDeclaration], ruby_floor: T.nilable(String), seeds: GemspecSeeds).returns(String) }
      def authored(gem, rows, ruby_floor:, seeds:)
        s = RECEIVER
        body = [
          %(#{s}.name = #{gem.name.inspect}),
          %(#{s}.version = File.read(File.expand_path(#{version_path(gem).inspect}, __dir__)).strip),
          %(#{s}.summary = #{gem.summary.inspect}),
          *identity(seeds, ruby_floor, s),
          %(#{s}.require_paths = #{REQUIRE_PATHS.inspect}),
          %(#{s}.bindir = #{BINDIR.inspect}),
          %(#{s}.executables = Dir.glob("#{BINDIR}/*", base: __dir__).map { |path| File.basename(path) }),
          "",
          DEPENDENCIES_MARKER, *dependencies(rows, s), END_MARKER,
          "",
          FILES_MARKER, *files(gem.files, s), END_MARKER,
        ]
        <<~RUBY
          # frozen_string_literal: true

          # Written by `dev deps update` for target #{gem.target} (dev.yml: `packager: rubygem`).
          # Yours to edit, except the `#{DEPENDENCIES_MARKER}` and `#{FILES_MARKER}` regions,
          # which dev rewrites from dependencies.rb and dev.yml on every update.
          Gem::Specification.new do |#{s}|
          #{indent(body, INDENT).join("\n")}
          end
        RUBY
      end

      # The identity lines a repository seeds, each only when it has a value.
      #
      # @param seeds [GemspecSeeds]
      # @param ruby_floor [String, nil]
      # @param s [String] the block variable
      # @return [Array<String>]
      sig { params(seeds: GemspecSeeds, ruby_floor: T.nilable(String), s: String).returns(T::Array[String]) }
      def identity(seeds, ruby_floor, s)
        lines = []
        lines << %(#{s}.authors = #{seeds.authors.inspect}) unless seeds.authors.empty?
        lines << %(#{s}.email = #{seeds.email.inspect}) unless seeds.email.empty?
        if (homepage = seeds.homepage)
          lines << %(#{s}.homepage = #{homepage.inspect})
        end
        if (license = seeds.license)
          lines << %(#{s}.license = #{license.inspect})
        end
        lines << %(#{s}.metadata["source_code_uri"] = #{homepage.inspect}) if homepage
        lines << %(#{s}.required_ruby_version = #{">= #{ruby_floor}".inspect}) if ruby_floor
        lines
      end

      # `VERSION` at the project root, from the gem's root: one `..` per
      # level of nesting.
      #
      # @param gem [GemTarget]
      # @return [String]
      sig { params(gem: GemTarget).returns(String) }
      def version_path(gem)
        return VERSION_FILE if gem.root == Lifecycle::PackagerSpec::Rubygem::ROOT

        "#{"../" * gem.root.split("/").size}#{VERSION_FILE}"
      end

      # The dependencies region's lines, unindented.
      #
      # @param rows [Array<ScopedDeclaration>]
      # @param s [String] the block variable
      # @return [Array<String>]
      sig { params(rows: T::Array[ScopedDeclaration], s: String).returns(T::Array[String]) }
      def dependencies(rows, s)
        rows.map do |row|
          terms = row.requirement.any? ? [] : @scheme.render(row.requirement).as_list
          "#{s}.add_dependency #{[row.name, *terms].map(&:inspect).join(", ")}"
        end
      end

      # The files region's lines, unindented: the selection as fnmatch
      # rules — for a pattern P, the files P matches and the files under a
      # directory P matches (only the latter for a directory-only pattern),
      # the last matching rule deciding, the list's own default for a file
      # none matches — over every file under the gemspec's directory.
      #
      # @param selection [Lifecycle::FileSelection]
      # @param s [String] the block variable
      # @return [Array<String>]
      sig { params(selection: Lifecycle::FileSelection, s: String).returns(T::Array[String]) }
      def files(selection, s)
        rules = selection.patterns.flat_map do |pattern|
          keep = !pattern.negated?
          under = ["#{pattern.glob}/**/*", keep]
          pattern.directory_only? ? [under] : [[pattern.glob, keep], under]
        end
        [
          "rules = #{rules.inspect}",
          %(#{s}.files = Dir.glob("**/*", File::FNM_DOTMATCH, base: __dir__).select do |path|),
          "#{INDENT}File.file?(File.join(__dir__, path)) &&",
          "#{INDENT * 2}rules.reduce(#{selection.included_by_default?}) { |kept, (glob, keep)| " \
            "File.fnmatch?(glob, path, File::FNM_PATHNAME | File::FNM_DOTMATCH) ? keep : kept }",
          "end.sort",
        ]
      end

      # +text+ with the region +marker+ opens rewritten to +body+ at the
      # marker's indentation.
      #
      # @param text [String]
      # @param marker [String]
      # @param body [Array<String>] unindented
      # @param gem [GemTarget] for the refusal
      # @return [String]
      # @raise [MissingMarkersError]
      sig { params(text: String, marker: String, body: T::Array[String], gem: GemTarget).returns(String) }
      def replace_region(text, marker, body, gem)
        lines = text.lines(chomp: true)
        start = lines.index { |line| line.match(MARKER_LINE)&.[](:marker) == marker }
        indent = start && T.must(T.must(lines[start]).match(MARKER_LINE))[:indent]
        finish = start && lines.index.with_index { |line, i| i > start && line.match?(MARKER_LINE) }
        unless start && finish && T.must(lines[finish]).strip == END_MARKER
          raise MissingMarkersError,
            "#{gem.gemspec} has no `#{marker}` region: add `#{DEPENDENCIES_MARKER}` … `#{END_MARKER}` around its " \
              "add_dependency lines and `#{FILES_MARKER}` … `#{END_MARKER}` around its `files =`, and dev maintains them (dev#941)"
        end

        lines[(start + 1)...finish] = indent(body, T.must(indent))
        "#{lines.join("\n")}\n"
      end

      # @param lines [Array<String>]
      # @param indent [String]
      # @return [Array<String>] each non-empty line prefixed
      sig { params(lines: T::Array[String], indent: String).returns(T::Array[String]) }
      def indent(lines, indent)
        lines.map { |line| line.empty? ? line : "#{indent}#{line}" }
      end
    end
  end
end

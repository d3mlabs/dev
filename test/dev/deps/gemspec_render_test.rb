# typed: false
# frozen_string_literal: true

require "fileutils"
require "test_helper"
require "dev/deps"
require "dev/deps/gem_target"
require "dev/deps/gemspec_render"
require "dev/deps/gemspec_seeds"
require "dev/lifecycle/file_selection"
require "dev/lifecycle/packager_spec"
require "dev/lifecycle/target_declaration"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Deps::GemspecRenderTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("gemspec-render-")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
    super
  end
  SPEC = Dev::Lifecycle::PackagerSpec
  FILES = Dev::Lifecycle::FileSelection

  SEEDS = Dev::Deps::GemspecSeeds.new(
    authors: ["JP Duchesne"], email: ["jp@example.com"], homepage: "https://github.com/d3mlabs/rspock", license: "MIT",
  )

  # The bundler rows of a dependencies.rb: a runtime group the gem consumes
  # and a test group it does not.
  DECLARATIONS = Dev::Deps.define do
    group :runtime do
      gem "zeitwerk", "~2.6"
      gem "sorbet-runtime"
    end
    group :test do
      gem "minitest", "^5.0"
    end
  end.declarations.freeze

  def gem_target(name: "rspock", root: ".", files: FILES.all, groups: [:runtime], target: "rspock", desc: "The gem")
    Dev::Deps::GemTarget.new(
      spec: SPEC::Rubygem.new(name:, root:, files:),
      target:, summary: desc, groups:,
    )
  end

  def render(gem = gem_target(), existing: nil, ruby_floor: "4.0", seeds: SEEDS, declarations: DECLARATIONS)
    Dev::Deps::GemspecRender.new.render(gem, declarations:, ruby_floor:, seeds:, existing:)
  end

  # What the region between a marker and its `# dev:end` holds.
  def region(text, marker)
    text[/^(\s*)# dev:#{marker}\n(.*?)^\1# dev:end\n/m, 2]
  end

  test "a gem without a gemspec gets one authored whole: identity seeded, the once-written lines, both regions" do
    When
    text = render

    Then
    text == <<~RUBY
      # frozen_string_literal: true

      # Written by `dev deps update` for target rspock (dev.yml: `packager: rubygem`).
      # Yours to edit, except the `# dev:dependencies` and `# dev:files` regions,
      # which dev rewrites from dependencies.rb and dev.yml on every update.
      Gem::Specification.new do |s|
        s.name = "rspock"
        s.version = File.read(File.expand_path("VERSION", __dir__)).strip
        s.summary = "The gem"
        s.authors = ["JP Duchesne"]
        s.email = ["jp@example.com"]
        s.homepage = "https://github.com/d3mlabs/rspock"
        s.license = "MIT"
        s.metadata["source_code_uri"] = "https://github.com/d3mlabs/rspock"
        s.required_ruby_version = ">= 4.0"
        s.require_paths = ["lib"]
        s.bindir = "exe"
        s.executables = Dir.glob("exe/*", base: __dir__).map { |path| File.basename(path) }

        # dev:dependencies
        s.add_dependency "zeitwerk", ">= 2.6.0", "< 2.7.0"
        s.add_dependency "sorbet-runtime"
        # dev:end

        # dev:files
        rules = []
        s.files = Dir.glob("**/*", File::FNM_DOTMATCH, base: __dir__).select do |path|
          File.file?(File.join(__dir__, path)) &&
            rules.reduce(true) { |kept, (glob, keep)| File.fnmatch?(glob, path, File::FNM_PATHNAME | File::FNM_DOTMATCH) ? keep : kept }
        end.sort
        # dev:end
      end
    RUBY
  end

  test "a nested gem reads the project's VERSION from above its root: #{root}" do
    When
    text = render(gem_target(name: "b", root:))

    Then
    text.include?(%(  s.version = File.read(File.expand_path(#{version_path.inspect}, __dir__)).strip\n))

    Where
    root        | version_path
    "gems/b"    | "../../VERSION"
    "b"         | "../VERSION"
  end

  test "a seed dev cannot read is left for the author, with no line to mislead: #{what}" do
    When
    text = render(seeds:, ruby_floor:)

    Then
    (text.lines.grep(/^  s\.(authors|email|homepage|license|metadata|required_ruby_version)/).map(&:strip)) == lines

    Where
    what                 | seeds                                                                 | ruby_floor | lines
    "nothing readable"   | Dev::Deps::GemspecSeeds.new                                           | nil        | []
    "an author, no home" | Dev::Deps::GemspecSeeds.new(authors: ["JP"], email: ["jp@x"])         | "3.3"      | ['s.authors = ["JP"]', 's.email = ["jp@x"]', 's.required_ruby_version = ">= 3.3"']
    "a home, no license" | Dev::Deps::GemspecSeeds.new(homepage: "https://x/y")                  | nil        | ['s.homepage = "https://x/y"', 's.metadata["source_code_uri"] = "https://x/y"']
  end

  test "the dependencies region holds one add_dependency per bundler row of the gem's groups, in declaration order, requirement in rubygems' terms: #{what}" do
    When
    text = render(gem_target(groups:))

    Then
    region(text, "dependencies") == expected

    Where
    what                    | groups              | expected
    "the runtime group"     | [:runtime]          | %(  s.add_dependency "zeitwerk", ">= 2.6.0", "< 2.7.0"\n  s.add_dependency "sorbet-runtime"\n)
    "two groups"            | [:test, :runtime]   | %(  s.add_dependency "zeitwerk", ">= 2.6.0", "< 2.7.0"\n  s.add_dependency "sorbet-runtime"\n  s.add_dependency "minitest", ">= 5.0.0", "< 6.0.0"\n)
    "a group with no gems"  | [:app]              | ""
  end

  test "a gemspec on disk keeps everything but the two regions, rewritten at the markers' own indentation against its own block variable" do
    Given "a hand-written gemspec with the markers, its own version and a stale region"
    existing = <<~RUBY
      Gem::Specification.new do |spec|
        spec.name = "rspock"
        spec.version = Rspock::VERSION
        spec.authors = ["Someone Else"]
        if true
            # dev:dependencies
            spec.add_dependency "old", "~> 1"
            # dev:end
        end
        spec.require_paths = ["lib"]
        # dev:files
        spec.files = Dir["lib/**/*"]
        # dev:end
        spec.metadata["rubygems_mfa_required"] = "true"
      end
    RUBY

    When
    text = render(gem_target(files: FILES.parse(["lib", "!lib/scratch"])), existing:)

    Then
    text == <<~RUBY
      Gem::Specification.new do |spec|
        spec.name = "rspock"
        spec.version = Rspock::VERSION
        spec.authors = ["Someone Else"]
        if true
            # dev:dependencies
            spec.add_dependency "zeitwerk", ">= 2.6.0", "< 2.7.0"
            spec.add_dependency "sorbet-runtime"
            # dev:end
        end
        spec.require_paths = ["lib"]
        # dev:files
        rules = [["**/lib", true], ["**/lib/**/*", true], ["lib/scratch", false], ["lib/scratch/**/*", false]]
        spec.files = Dir.glob("**/*", File::FNM_DOTMATCH, base: __dir__).select do |path|
          File.file?(File.join(__dir__, path)) &&
            rules.reduce(false) { |kept, (glob, keep)| File.fnmatch?(glob, path, File::FNM_PATHNAME | File::FNM_DOTMATCH) ? keep : kept }
        end.sort
        # dev:end
        spec.metadata["rubygems_mfa_required"] = "true"
      end
    RUBY
  end

  test "rendering twice over its own output changes nothing" do
    Given
    first = render

    When
    second = render(existing: first)

    Then
    second == first
  end

  test "a gemspec on disk without both marker pairs is refused naming the file and the markers to add: #{what}" do
    When
    render(gem_target(root: "gems/rspock"), existing:)

    Then
    e = raises Dev::Deps::GemspecRender::MissingMarkersError
    e.message == "gems/rspock/rspock.gemspec has no #{missing} region: add `# dev:dependencies` … `# dev:end` around its " \
      "add_dependency lines and `# dev:files` … `# dev:end` around its `files =`, and dev maintains them (dev#941)"

    Where
    what                  | existing | missing
    "no markers at all"   | "Gem::Specification.new do |s|\nend\n"                                           | "`# dev:dependencies`"
    "files only"          | "Gem::Specification.new do |s|\n  # dev:files\n  # dev:end\nend\n"               | "`# dev:dependencies`"
    "dependencies only"   | "Gem::Specification.new do |s|\n  # dev:dependencies\n  # dev:end\nend\n"        | "`# dev:files`"
    "an unclosed region"  | "Gem::Specification.new do |s|\n  # dev:dependencies\n  # dev:files\n  # dev:end\nend\n" | "`# dev:dependencies`"
  end

  test "the files region, evaluated in the gem's root, selects what FileSelection selects: #{patterns.inspect}" do
    Given "a tree with dotfiles, nesting, and a scratch directory"
    root = Pathname(Dir.mktmpdir("dev-gemspec-files-", @tmp))
    %w[lib/rspock.rb lib/rspock/ast.rb lib/scratch/x.rb bin/rspock exe/rspock LICENSE README.md VERSION .rubocop.yml
       test/a_test.rb test/fixtures/a.tmp lib/a.tmp].each do |file|
      (root / file).dirname.mkpath
      (root / file).write(file)
    end
    files = FILES.parse(patterns)

    When
    text = render(gem_target(files:))
    s = Struct.new(:files).new
    expression = region(text, "files")
    # What `gem build` does: the gemspec evaluated with __dir__ at the gem's root.
    binding.eval(expression, (root / "rspock.gemspec").to_s)

    Then
    s.files.sort == files.select(root).map(&:to_s).sort

    Where
    patterns                               | _
    []                                     | nil
    ["lib", "LICENSE"]                     | nil
    ["lib", "!lib/scratch", "!*.tmp"]      | nil
    ["!test", "!.rubocop.yml"]             | nil
    ["/bin", "exe/", "lib/*.rb"]           | nil
    ["**/*.rb", "!scratch/"]               | nil
  end
end

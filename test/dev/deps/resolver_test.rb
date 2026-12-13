# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/admission"
require "dev/deps/brew_repository"
require "dev/deps/oci_repository"
require "dev/deps/resolver"
require "dev/deps/repository"
require "dev/deps/artifact"
require "dev/deps/package"
require "dev/deps/package_address"
require "dev/deps/package_version"
require "dev/deps/declaration"
require "dev/deps/declarations"
require "dev/deps/dependency_target"
require "dev/deps/scope"
require "dev/deps/scoped_declaration"
require "dev/deps/requirement"
require "dev/deps/series_head"
require "dev/deps/version_scheme"
require "dev/lifecycle/series"
require "dev/deps/brew_scheme"
require "dev/deps/gem_scheme"
require "dev/deps/pep440_scheme"
require "dev/deps/semver_scheme"
require "dev/deps/steam_scheme"
require "dev/deps/tag_scheme"

# Stub repository over a canned universe: name -> [PackageVersion, ...],
# and heads: name -> [SeriesHead, ...] for a store that keeps per-series
# pointers. Records every find call (id) and at call (id + revision) for
# assertion. addressed: maps revision -> PackageVersion; an unmapped
# revision falls through to the base's NoAddressableSpaceError.
class StubRepository < Dev::Deps::Repository
  attr_reader :finds, :ats

  def initialize(universes: {}, addressed: {}, heads: {})
    @universes = universes
    @addressed = addressed
    @heads = heads
    @finds = []
    @ats = []
  end

  def find(id)
    @finds << { id: id }
    versions = @universes.fetch(id.name) do
      raise Dev::Deps::Repository::PackageNotFoundError, "no package #{id.name}"
    end
    Dev::Deps::Package.new(id: id, versions: versions, heads: @heads.fetch(id.name, []))
  end

  def at(id, revision)
    @ats << { id: id, revision: revision }
    @addressed.fetch(revision) { super }
  end
end

# A scheme for universes whose version strings carry no order (SHAs,
# labels): Any and an exact match satisfy, nothing else; the universe's
# reported order stands.
class PassthroughScheme < Dev::Deps::VersionScheme
  def satisfies?(version, requirement)
    return true if requirement.any?

    requirement.is_a?(Dev::Deps::Requirement::Exact) && requirement.version == version.version
  end

  def sort(versions)
    versions.dup
  end
end

transform!(RSpock::AST::Transformation)
class Dev::Deps::ResolverTest < Minitest::Test
  LINUX_IMAGE = Dev::Deps::Environment::Image.new(name: "app-linux")
  DARWIN = Dev::Deps::Environment::Host.new(os: :darwin)
  LINUX = Dev::Deps::Environment::Host.new(os: :linux)

  include SorbetHelper

  Requirement = Dev::Deps::Requirement

  # Shorthand: a PackageVersion universe entry. dependencies: takes the
  # Declaration list of a Resolved claim; pass declarations: for ToolOwned.
  def version(v, digest: nil, source: nil, platforms: [], dependencies: [], metadata: {},
              artifacts: {}, targets: {}, declarations: nil)
    Dev::Deps::PackageVersion.new(
      version: v, digest: digest, source: source, platforms: platforms, artifacts: artifacts, targets: targets,
      declarations: declarations || Dev::Deps::Declarations::Resolved.new(dependencies),
      metadata: metadata,
    )
  end

  # A ficsit-shaped universe entry: SMR's two targets as artifacts, each
  # named in dev's grammar as the repository reports them.
  def sml_version(v = "3.12.0")
    version(
      v,
      platforms: ["Windows", "LinuxServer"],
      artifacts: {
        "Windows" => Dev::Deps::Artifact.new(uri: "https://x/win.zip", digest: "SHA256=w"),
        "LinuxServer" => Dev::Deps::Artifact.new(uri: "https://x/linux.zip", digest: "SHA256=l"),
      },
      targets: { "SML-win64" => "Windows", "SML-server-linux64" => "LinuxServer" },
    )
  end

  # Shorthand: a transitive declaration as a Repository would report it —
  # integration stamped, requirement already in dev's language.
  def edge(name, requirement, integration: :ficsit)
    Dev::Deps::Declaration.new(
      name: name,
      integration: integration,
      requirement: Requirement.parse(requirement),
    )
  end

  # Shorthand: assemble the Declaration + Scope composition from flat kwargs;
  # the requirement is an expression in dev's language, the targets names
  # in dev's target grammar.
  def declaration(name:, integration:, requirement: nil, options: {}, coordinate: nil, revision: nil, group: :app,
                  targets: [], env: nil, environment: nil, materialization: {})
    Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(
        name:, integration:, requirement: Requirement.parse(requirement), options:, coordinate:, revision:,
      ),
      scope: Dev::Deps::Scope.new(group:, env:, environment:),
      targets: targets.map { |target| Dev::Deps::DependencyTarget.parse(target, dependency: name) },
      materialization:,
    )
  end

  def resolver_for(integration, repo, scheme: PassthroughScheme.new)
    Dev::Deps::Resolver.new(repositories: { integration => repo }, schemes: { integration => scheme })
  end

  test "mints a pin per declaration from each package's facts" do
    Given "two independent single-version universes"
    repo = StubRepository.new(universes: {
      "boost" => [version("sha1")],
      "gtest" => [version("sha2", digest: "SHA256=abc", source: "sha2-full")],
    })
    declarations = [
      declaration(name: "boost", integration: :cmake, group: :app),
      declaration(name: "gtest", integration: :cmake, group: :test),
    ]

    When "resolving"
    result = resolver_for(:cmake, repo).resolve(declarations)

    Then "each pin carries the version's facts and the declaration's axes"
    result.map(&:name).sort == ["boost", "gtest"]
    result.find { |d| d.name == "boost" }.version == "sha1"
    boost = result.find { |d| d.name == "boost" }
    boost.integration == :cmake
    boost.group == :app
    result.find { |d| d.name == "gtest" }.hash == "SHA256=abc"
    result.find { |d| d.name == "gtest" }.source == "sha2-full"
    boost.source.nil?
  end

  test "picks the highest satisfying version per the integration's scheme" do
    Given "a multi-version universe and a semver range"
    repo = StubRepository.new(universes: {
      "SML" => [version("3.12.0"), version("3.13.1"), version("4.0.0")],
    })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :app, requirement: "^3.12"),
    ]

    When "resolving with SemverScheme"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then "the highest in-range version wins — not the highest overall"
    result[0].version == "3.13.1"
  end

  test "a pip range locks #{expected} from {0.26.0, 0.27.0rc1} under #{requirement.inspect} (dev#349)" do
    Given "PyPI's universe for scikit-image the day 0.27.0rc1 was published"
    repo = StubRepository.new(universes: {
      "scikit-image" => [version("0.26.0"), version("0.27.0rc1")],
    })
    declarations = [
      declaration(name: "scikit-image", integration: :pip, group: :app, requirement:),
    ]

    When "resolving with Pep440Scheme"
    result = resolver_for(:pip, repo, scheme: Dev::Deps::Pep440Scheme.new).resolve(declarations)

    Then "a pre-release is locked only where the requirement names one, as pip installs"
    result[0].version == expected

    Where
    requirement   | expected
    ">=0.22"      | "0.26.0"
    ">=0.27.0rc1" | "0.27.0rc1"
  end

  # A gh-shaped universe deploying heads: 1.3.0, 1.4.0 and 2.0.0 cut, v1
  # rolled back to 1.3.0 (the deploy that moved the workflow back), v2 at
  # 2.0.0; heads: which series tags exist.
  def deployed(*majors)
    pointers = { 1 => head(1, "1.3.0"), 2 => head(2, "2.0.0") }
    StubRepository.new(
      universes: { "ai-flow" => [version("1.3.0", source: "sha13"), version("1.4.0", source: "sha14"), version("2.0.0", source: "sha20")] },
      heads: { "ai-flow" => majors.map { |major| pointers.fetch(major) } },
    )
  end

  def head(major, version)
    Dev::Deps::SeriesHead.new(series: Dev::Lifecycle::Series.new(major), version:)
  end

  def gh_ask(requirement)
    [declaration(name: "ai-flow", integration: :gh, requirement:, coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow"))]
  end

  test "a range resolves among the deployed releases: #{requirement.inspect} → #{expected}" do
    Given "tags 1.3.0, 1.4.0, 2.0.0 with v1 → 1.3.0 and v2 → 2.0.0"
    repo = deployed(1, 2)

    When "resolving under TagScheme"
    pin = resolver_for(:gh, repo, scheme: Dev::Deps::TagScheme.new).resolve(gh_ask(requirement)).fetch(0)

    Then "a release past its series' head is passed over whatever the range's spelling; an exact ask names its release; the report says which rule chose and what was passed over"
    pin.version == expected
    pin.source == source
    pin.rule.explanation == rule

    Where
    requirement   | expected | source  | rule
    "^1"          | "1.3.0"  | "sha13" | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    ">= 1, < 2"   | "1.3.0"  | "sha13" | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    ">= 1"        | "2.0.0"  | "sha20" | "series head v2 → 2.0.0; 1.4.0 cut, not deployed"
    ">= 1, < 3"   | "2.0.0"  | "sha20" | "series head v2 → 2.0.0; 1.4.0 cut, not deployed"
    ">= 1.4"      | "2.0.0"  | "sha20" | "series head v2 → 2.0.0; 1.4.0 cut, not deployed"
    "^1.2"        | "1.3.0"  | "sha13" | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    "= 1.4.0"     | "1.4.0"  | "sha14" | "greatest satisfying"
  end

  test "a range only undeployed releases satisfy is refused, naming the declaration, the release and the head" do
    Given "v1 → 1.3.0 while 1.4.0 is cut"
    repo = deployed(1, 2)

    When "resolving a range inside series 1 above the head"
    resolver_for(:gh, repo, scheme: Dev::Deps::TagScheme.new).resolve(gh_ask(">= 1.4, < 2"))

    Then
    error = raises Dev::Deps::Resolver::NoSatisfyingVersionError
    error.message == "ai-flow `>=1.4 <2`: 1.4.0 is cut past v1 → 1.3.0 — a range resolves among deployed releases; name it (tag: \"1.4.0\") or wait for its deploy"
  end

  test "a universe with no heads admits every release; one with heads admits nothing of a series that keeps no pointer" do
    Given "the same tags with no series tag at all, and with v1 only while 2.0.0 is cut but never deployed"
    derived = deployed
    one_deployed = deployed(1)

    When "resolving ^1 on the derived repo, and >= 1 on the one with v1 alone"
    on_derived = resolver_for(:gh, derived, scheme: Dev::Deps::TagScheme.new).resolve(gh_ask("^1")).fetch(0)
    one_series = resolver_for(:gh, one_deployed, scheme: Dev::Deps::TagScheme.new).resolve(gh_ask("^1")).fetch(0)
    spanning = resolver_for(:gh, one_deployed, scheme: Dev::Deps::TagScheme.new).resolve(gh_ask(">= 1")).fetch(0)

    Then "derived: 1.4.0 by the only rule there is, with nothing to report; v1 alone: its head, for the span too — the undeployed 2.0.0 is passed over"
    on_derived.version == "1.4.0"
    on_derived.rule == Dev::Deps::SelectionRule::Greatest.new(beside: [], passed_over: [])
    on_derived.rule.explanation.nil?
    one_series.version == "1.3.0"
    one_series.rule == Dev::Deps::SelectionRule::Head.new(head: head(1, "1.3.0"), passed_over: ["1.4.0"])
    spanning.version == "1.3.0"
    spanning.rule == Dev::Deps::SelectionRule::Head.new(head: head(1, "1.3.0"), passed_over: ["1.4.0", "2.0.0"])
  end

  test "a head at a pre-release is the series' deployed state: a range that excludes it has nothing deployed to take" do
    Given "v1 pointing at a pre-release below the series floor, so ^1 does not admit it"
    repo = StubRepository.new(
      universes: { "ai-flow" => [version("1.0.0-rc.1"), version("1.0.0"), version("1.1.0")] },
      heads: { "ai-flow" => [head(1, "1.0.0-rc.1")] },
    )

    When "resolving ^1"
    resolver_for(:gh, repo, scheme: Dev::Deps::TagScheme.new).resolve(gh_ask("^1"))

    Then
    error = raises Dev::Deps::Resolver::NoSatisfyingVersionError
    error.message.start_with?("ai-flow `^1`: 1.0.0, 1.1.0 are cut past v1 → 1.0.0-rc.1")
  end

  test "an addressed declaration has no rule: the author chose" do
    Given "a universe with heads and a sha-addressed declaration"
    repo = StubRepository.new(heads: { "json" => [head(1, "1.0.0")] }, addressed: { "9cca280a" => version("9cca280a", source: "9cca280a") })

    When "resolving the address"
    pin = resolver_for(:gh, repo, scheme: Dev::Deps::TagScheme.new)
      .resolve([declaration(name: "json", integration: :gh, coordinate: Dev::Deps::RepoSlug.new(slug: "nlohmann/json"), revision: "9cca280a")]).fetch(0)

    Then
    pin.version == "9cca280a"
    pin.rule.nil?
    repo.finds.empty?
  end

  test "skips universe versions the scheme cannot parse instead of failing" do
    Given "a universe polluted with a non-semver tag"
    repo = StubRepository.new(universes: {
      "SML" => [version("not-a-version"), version("3.12.0")],
    })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :app, requirement: "^3.0"),
    ]

    When "resolving with SemverScheme"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then "the unparseable candidate is simply not a candidate"
    result[0].version == "3.12.0"
  end

  test "raises NoSatisfyingVersionError when nothing in the universe qualifies" do
    Given "a universe entirely below the requirement"
    repo = StubRepository.new(universes: { "SML" => [version("2.0.0")] })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :app, requirement: "^3.0"),
    ]

    When "resolving"
    resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then
    raises Dev::Deps::Resolver::NoSatisfyingVersionError
  end

  test "NoSatisfyingVersionError carries the scheme's own explanation when it has one (dev#451)" do
    Given "a Steam universe whose public tip has moved past the pinned buildid"
    repo = StubRepository.new(universes: { "SatisfactoryServer" => [version("26000000", metadata: { "branch" => "public" })] })
    declarations = [
      declaration(name: "SatisfactoryServer", integration: :steam, group: :integration, coordinate: Dev::Deps::SteamBranch.new(app: "1690800"),
        requirement: "= 25782485"),
    ]

    When "resolving"
    resolver_for(:steam, repo, scheme: Dev::Deps::SteamScheme.new).resolve(declarations)

    Then "the error says what moved and how to fix the declaration, not how many versions the universe held"
    error = raises(Dev::Deps::Resolver::NoSatisfyingVersionError)
    error.message.include?("buildid 25782485 is no longer the tip of `public` (now 26000000)")
    !error.message.include?("universe: 1 version(s)")
  end

  test "raises ConflictingDeclarationError when one name carries two requirements" do
    Given "the same dep declared with disagreeing requirements"
    repo = StubRepository.new(universes: { "SML" => [version("3.12.0")] })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :app, requirement: "^3.0"),
      declaration(name: "SML", integration: :ficsit, group: :test, requirement: "^2.0"),
    ]

    When "resolving"
    error = assert_raises(Dev::Deps::Resolver::ConflictingDeclarationError) do
      resolver_for(:ficsit, repo).resolve(declarations)
    end

    Then "the error carries the package and both asks, and names the package the way the manifest does"
    error.id == Dev::Deps::PackageId.new(integration: :ficsit, name: "SML")
    error.asks.size == 2
    error.message.start_with?("SML (ficsit) is declared with disagreeing asks: ")
  end

  test "resolves the same name declared under two integrations independently" do
    Given "ffi declared under both bundler and brew"
    bundler_repo = StubRepository.new(universes: { "ffi" => [version("1.17.0")] })
    brew_repo = StubRepository.new(universes: { "ffi" => [version("3.4.0")] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { bundler: bundler_repo, brew: brew_repo },
      schemes: { bundler: PassthroughScheme.new, brew: PassthroughScheme.new },
    )
    declarations = [
      declaration(name: "ffi", integration: :bundler, group: :app),
      declaration(name: "ffi", integration: :brew, group: :app),
    ]

    When "resolving"
    result = resolver.resolve(declarations)

    Then "both resolve, each in its own integration's universe"
    result.size == 2
    result.map { |d| [d.integration, d.version] }.sort == [[:brew, "3.4.0"], [:bundler, "1.17.0"]].sort
  end

  test "same name under two integrations with different requirements is not a conflict" do
    Given "each integration constrains its own ffi differently"
    bundler_repo = StubRepository.new(universes: { "ffi" => [version("1.17.0")] })
    brew_repo = StubRepository.new(universes: { "ffi" => [version("3.4.0")] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { bundler: bundler_repo, brew: brew_repo },
      schemes: { bundler: Dev::Deps::SemverScheme.new, brew: Dev::Deps::SemverScheme.new },
    )
    declarations = [
      declaration(name: "ffi", integration: :bundler, group: :app, requirement: "^1.0"),
      declaration(name: "ffi", integration: :brew, group: :app, requirement: "^3.0"),
    ]

    When "resolving"
    result = resolver.resolve(declarations)

    Then "no ConflictingDeclarationError — requirements are scoped per integration"
    result.size == 2
  end

  test "transitive edge resolves within its own integration's namespace" do
    Given "a ficsit mod with an edge to zlib, and brew's zlib also declared"
    ficsit_repo = StubRepository.new(universes: {
      "SML" => [version("3.12.0", dependencies: [edge("zlib", nil)])],
      "zlib" => [version("1.3.1")],
    })
    brew_repo = StubRepository.new(universes: { "zlib" => [version("1.2.0")] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { ficsit: ficsit_repo, brew: brew_repo },
      schemes: { ficsit: Dev::Deps::SemverScheme.new, brew: PassthroughScheme.new },
    )
    declarations = [
      declaration(name: "zlib", integration: :brew, group: :app),
      declaration(name: "SML", integration: :ficsit, group: :app),
    ]

    When "resolving"
    result = resolver.resolve(declarations)

    Then "zlib resolved twice, once per integration, from each one's universe"
    result.size == 3
    zlibs = result.select { |d| d.name == "zlib" }
    zlibs.map(&:integration).sort == [:brew, :ficsit]
    zlibs.find { |d| d.integration == :ficsit }.version == "1.3.1"
    zlibs.find { |d| d.integration == :brew }.version == "1.2.0"
  end

  test "raises UnknownIntegrationError for unregistered integration" do
    Given "a declaration referencing an unregistered integration"
    resolver = Dev::Deps::Resolver.new(repositories: {}, schemes: {})
    declarations = [declaration(name: "foo", integration: :unknown, group: :app)]

    When "resolving"
    resolver.resolve(declarations)

    Then
    raises Dev::Deps::Resolver::UnknownIntegrationError
  end

  test "find receives identity only — the source on the id, never the requirement" do
    Given "a pinned-identity declaration (gh-style)"
    repo = StubRepository.new(universes: { "engine" => [version("5.8.0")] })
    declarations = [
      declaration(name: "engine", integration: :gh, group: :editor,
        requirement: "= 5.8.0", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/unreal-engine")),
    ]

    When "resolving with the gh tag scheme"
    resolver_for(:gh, repo, scheme: Dev::Deps::TagScheme.new).resolve(declarations)

    Then "the declaration's source rides the id; the tag stays scheme-side"
    repo.finds == [{ id: Dev::Deps::PackageAddress.new(integration: :gh, name: "engine", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/unreal-engine")) }]
  end

  test "attaches env from the declaration onto minted metadata" do
    Given "declarations with and without the install-scoping axis"
    repo = StubRepository.new(universes: {
      "UnrealEngineMac" => [version("5.8.0", metadata: { "repo" => "d3mlabs/unreal-engine" })],
      "ruby" => [version("4.0")],
    })
    declarations = [
      declaration(name: "UnrealEngineMac", integration: :gh, group: :editor),
      declaration(name: "ruby", integration: :gh, group: :build, env: "ci"),
    ]

    When "resolving"
    result = resolver_for(:gh, repo).resolve(declarations)

    Then "env lands in metadata, existing metadata intact, the axis never reaches find"
    mac = result.find { |d| d.name == "UnrealEngineMac" }
    mac.metadata.key?("env") == false
    mac.metadata["repo"] == "d3mlabs/unreal-engine"
    result.find { |d| d.name == "ruby" }.metadata["env"] == "ci"
  end

  test "walks transitive edges, inheriting group, environment, and env" do
    Given "a scoped parent whose chosen version has an edge"
    repo = StubRepository.new(universes: {
      "parent" => [version("1.0.0", dependencies: [edge("child", "^2.0")])],
      "child" => [version("2.0.0"), version("3.0.0")],
    })
    declarations = [
      declaration(name: "parent", integration: :ficsit, group: :test, environment: DARWIN, env: "ci"),
    ]

    When "resolving"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then "the child resolved under the edge requirement with the parent's scoping, recorded as admitted by the parent; the parent, a row's own, by nothing"
    child = result.find { |d| d.name == "child" }
    child.version == "2.0.0"
    child.group == :test
    child.metadata["environments"] == { "host" => ["darwin"] }
    child.metadata["env"] == "ci"
    child.admissions == [Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :ficsit, name: "parent"))]
    result.find { |d| d.name == "parent" }.admissions == []
  end

  test "resolves deep transitive chains and terminates on cycles" do
    Given "a depends on b, b depends on c, c depends back on a"
    repo = StubRepository.new(universes: {
      "a" => [version("1.0.0", dependencies: [edge("b", nil)])],
      "b" => [version("2.0.0", dependencies: [edge("c", nil)])],
      "c" => [version("3.0.0", dependencies: [edge("a", nil)])],
    })
    declarations = [declaration(name: "a", integration: :ficsit, group: :app)]

    When "resolving"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then "each package resolved exactly once"
    result.map(&:name).sort == ["a", "b", "c"]
    repo.finds.size == 3
  end

  test "resolves diamond dependencies without duplication" do
    Given "a depends on b and c, both depend on d"
    repo = StubRepository.new(universes: {
      "a" => [version("1.0.0", dependencies: [edge("b", nil), edge("c", nil)])],
      "b" => [version("1.0.0", dependencies: [edge("d", nil)])],
      "c" => [version("1.0.0", dependencies: [edge("d", nil)])],
      "d" => [version("1.0.0")],
    })
    declarations = [declaration(name: "a", integration: :ficsit, group: :app)]

    When "resolving"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then "d is admitted by both, each named once, sorted"
    result.size == 4
    result.map(&:name).sort == ["a", "b", "c", "d"]
    result.find { |d| d.name == "d" }.admissions == %w[b c].map { |name| Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :ficsit, name:)) }
  end

  test "does not duplicate deps declared directly and reachable transitively" do
    Given "overlapping direct and transitive deps"
    repo = StubRepository.new(universes: {
      "a" => [version("1.0.0", dependencies: [edge("b", nil)])],
      "b" => [version("1.0.0")],
    })
    declarations = [
      declaration(name: "a", integration: :ficsit, group: :app),
      declaration(name: "b", integration: :ficsit, group: :app),
    ]

    When "resolving"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then
    result.size == 2
  end

  test "a Published claim is read for the version picked and no other, its edges walked under the row's scope — a dev-released upstream's exported pins" do
    Given "a gh universe of two releases, each publishing its exports; the exports name a ficsit mod and a gh repo at a coordinate"
    reads = []
    published = lambda do |tag, exports|
      Dev::Deps::Declarations::Published.new do
        reads << tag
        exports
      end
    end
    gh_repo = StubRepository.new(universes: {
      "ai-flow" => [
        version("v1.0.0", declarations: published.call("v1.0.0", [Dev::Deps::Edge.new(declaration: edge("SML", "3.12.0"))])),
        version("v1.1.2", declarations: published.call("v1.1.2", [
          Dev::Deps::Edge.new(declaration: edge("SML", "3.12.0")),
          Dev::Deps::Edge.new(declaration: Dev::Deps::Declaration.new(
            name: "dev", integration: :gh, requirement: Requirement::Exact.new(version: "v0.9.1"),
            coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/dev"),
          )),
        ])),
      ],
      "dev" => [version("v0.9.1")],
    })
    ficsit_repo = StubRepository.new(universes: { "SML" => [sml_version] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { gh: gh_repo, ficsit: ficsit_repo },
      schemes: { gh: PassthroughScheme.new, ficsit: Dev::Deps::SemverScheme.new },
    )
    declarations = [declaration(name: "ai-flow", integration: :gh, group: :build, environment: LINUX)]

    When "resolving"
    result = resolver.resolve(declarations)

    Then "only the picked version's claim (the last reported, unconstrained) was read; its pins are in the lock under the row's group and environment, each from its own universe at the coordinate exported"
    reads == ["v1.1.2"]
    by_ai_flow = [Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow"))]
    result.map { |pin| [pin.integration, pin.name, pin.version, pin.group, pin.metadata["environments"], pin.admissions] } == [
      [:gh, "ai-flow", "v1.1.2", :build, { "host" => ["linux"] }, []],
      [:ficsit, "SML", "3.12.0", :build, { "host" => ["linux"] }, by_ai_flow],
      [:gh, "dev", "v0.9.1", :build, { "host" => ["linux"] }, by_ai_flow],
    ]
    gh_repo.finds.last[:id] == Dev::Deps::PackageAddress.new(integration: :gh, name: "dev", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/dev"))
  end

  test "a Published edge that carries its pin is minted from it, the universe never asked — a brew pin at a version brew no longer offers locks at that version (dev#915)" do
    Given "a dev-released upstream exporting a brew pin at 1.7.1 with its source and facts; brew's universe has moved on to 1.8.0"
    carried = Dev::Deps::PackageVersion.carried(
      version: "1.7.1", digest: nil, source: "homebrew/core@abc123",
      metadata: { "tap" => "homebrew/core", "tap_commit" => "abc123", "format" => "bottle" },
    )
    jq = Dev::Deps::Declaration.new(
      name: "jq", integration: :brew, requirement: Requirement::Exact.new(version: "1.7.1"),
      coordinate: Dev::Deps::TapName.new(name: "homebrew/core"),
    )
    gh_repo = StubRepository.new(universes: {
      "ai-flow" => [version("v1.1.2", declarations: Dev::Deps::Declarations::Published.new { [Dev::Deps::Edge.new(declaration: jq, carried:)] })],
    })
    brew_repo = StubRepository.new(universes: { "jq" => [version("1.8.0")] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { gh: gh_repo, brew: brew_repo },
      schemes: { gh: PassthroughScheme.new, brew: PassthroughScheme.new },
    )

    When "resolving"
    result = resolver.resolve([declaration(name: "ai-flow", integration: :gh, group: :build)])

    Then "jq is pinned at the carried version with the carried source and facts, in the row's group; brew was never asked"
    result.map { |pin| [pin.integration, pin.name, pin.version, pin.source, pin.group] } == [
      [:gh, "ai-flow", "v1.1.2", nil, :build],
      [:brew, "jq", "1.7.1", "homebrew/core@abc123", :build],
    ]
    result.last.metadata.slice("tap", "tap_commit", "format") == { "tap" => "homebrew/core", "tap_commit" => "abc123", "format" => "bottle" }
    result.last.rule.nil?
    brew_repo.finds.empty?
  end

  test "the project's own row for a package a Published edge carries takes the version over — the project locks what it declares (dev#911)" do
    Given "the upstream carries jq at 1.7.1; the project declares jq itself"
    carried = Dev::Deps::PackageVersion.carried(version: "1.7.1", digest: nil, source: "homebrew/core@abc123", metadata: {})
    jq = Dev::Deps::Declaration.new(name: "jq", integration: :brew, requirement: Requirement::Exact.new(version: "1.7.1"))
    gh_repo = StubRepository.new(universes: {
      "ai-flow" => [version("v1.1.2", declarations: Dev::Deps::Declarations::Published.new { [Dev::Deps::Edge.new(declaration: jq, carried:)] })],
    })
    brew_repo = StubRepository.new(universes: { "jq" => [version("1.8.0")] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { gh: gh_repo, brew: brew_repo },
      schemes: { gh: PassthroughScheme.new, brew: PassthroughScheme.new },
    )

    When "resolving"
    result = resolver.resolve([
      declaration(name: "ai-flow", integration: :gh, group: :build),
      declaration(name: "jq", integration: :brew, group: :build),
    ])

    Then "jq resolves against brew's universe as the project asked, no conflict raised"
    result.map { |pin| [pin.name, pin.version] } == [["ai-flow", "v1.1.2"], ["jq", "1.8.0"]]
    brew_repo.finds.size == 1
  end

  test "a ToolOwned claim resolves as a single pin with nothing walked" do
    Given "a bundler-style version whose tool owns the transitive closure"
    repo = StubRepository.new(universes: {
      "rails" => [version("7.1.0", declarations: Dev::Deps::Declarations::ToolOwned.new)],
    })
    declarations = [declaration(name: "rails", integration: :bundler, group: :app)]

    When "resolving"
    result = resolver_for(:bundler, repo).resolve(declarations)

    Then "one pin, one find — dev never pretends to see the tool's closure"
    result.map(&:name) == ["rails"]
    repo.finds.size == 1
  end

  test "a row with no targets locks every target the version publishes, keyed by dev target name (dev#838)" do
    Given "a mod publishing two targets, declared bare"
    repo = StubRepository.new(universes: { "SML" => [sml_version] })
    declarations = [declaration(name: "SML", integration: :ficsit, group: :app)]

    When "resolving"
    result = resolver_for(:ficsit, repo).resolve(declarations)

    Then "the pin's targets block carries both in the publisher's order, SMR's spelling nowhere, a hash each and no link (dev#835); no single hash"
    result[0].metadata["targets"] == {
      "SML-win64" => { "hash" => "SHA256=w" },
      "SML-server-linux64" => { "hash" => "SHA256=l" },
    }
    !result[0].metadata.key?("platforms")
    result[0].hash.nil?
  end

  test "a row's targets narrow the block to the named targets (dev#838)" do
    Given "a mod publishing two targets, declared for the Linux server alone"
    repo = StubRepository.new(universes: { "SML" => [sml_version] })
    declarations = [declaration(name: "SML", integration: :ficsit, group: :app, targets: ["SML-server-linux64"])]

    When "resolving"
    result = resolver_for(:ficsit, repo).resolve(declarations)

    Then "the block holds the named target's artifact alone; no single hash"
    result[0].metadata["targets"] == { "SML-server-linux64" => { "hash" => "SHA256=l" } }
    result[0].hash.nil?
  end

  test "targets union across the rows declaring one package, in the publisher's order (dev#838)" do
    Given "SML declared in :app for the client and in :integration for the Linux server"
    repo = StubRepository.new(universes: { "SML" => [sml_version] })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :integration, targets: ["SML-server-linux64"]),
      declaration(name: "SML", integration: :ficsit, group: :app, targets: ["SML-win64"]),
    ]

    When "resolving"
    result = resolver_for(:ficsit, repo).resolve(declarations)

    Then "found once; the pin locks both, as the publisher orders them"
    result.size == 1
    repo.finds.size == 1
    result[0].metadata["targets"].keys == ["SML-win64", "SML-server-linux64"]
  end

  test "a row with no targets beside a narrowed row widens the pin back to every published target (dev#838)" do
    Given "SML declared bare in :app and narrowed in :integration"
    repo = StubRepository.new(universes: { "SML" => [sml_version] })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :integration, targets: ["SML-server-linux64"]),
      declaration(name: "SML", integration: :ficsit, group: :app),
    ]

    When "resolving"
    result = resolver_for(:ficsit, repo).resolve(declarations)

    Then "unspecified is every target, as an unspecified host is every host"
    result[0].metadata["targets"].keys == ["SML-win64", "SML-server-linux64"]
  end

  test "merges the declaration's materialization into the pin's metadata" do
    Given "an install-instruction-carrying declaration (gh-style)"
    repo = StubRepository.new(universes: { "engine" => [version("5.8.0", metadata: { "commit" => "abc" })] })
    declarations = [
      declaration(name: "engine", integration: :gh, group: :editor,
        requirement: "= 5.8.0",
        materialization: { "asset_pattern" => "*.tar.zst.*", "build" => "make install" }),
    ]

    When "resolving"
    result = resolver_for(:gh, repo, scheme: Dev::Deps::TagScheme.new).resolve(declarations)

    Then "version facts and install instructions meet in the pin, nothing lost"
    result[0].metadata["commit"] == "abc"
    result[0].metadata["asset_pattern"] == "*.tar.zst.*"
    result[0].metadata["build"] == "make install"
  end

  test "a scheme-less integration resolves an empty ask over the universe as reported" do
    Given "a url-style singleton universe and no scheme registered"
    repo = StubRepository.new(universes: {
      "boost" => [version("", digest: "SHA256=abc", metadata: { "url" => "https://example.com/b.tar.gz" })],
    })
    resolver = Dev::Deps::Resolver.new(repositories: { url: repo }, schemes: {})
    declarations = [
      declaration(name: "boost", integration: :url, group: :app,
        coordinate: Dev::Deps::Url.new(url: "https://example.com/b.tar.gz"),
        materialization: { "version_label" => "boost-1.90.0" }),
    ]

    When "resolving"
    result = resolver.resolve(declarations)

    Then "the singleton pins; the display label is promoted into the version slot"
    result.size == 1
    result[0].version == "boost-1.90.0"
    result[0].hash == "SHA256=abc"
    result[0].metadata["url"] == "https://example.com/b.tar.gz"
    !result[0].metadata.key?("version_label")
  end

  test "an unlabeled scheme-less singleton mints a nil pin version" do
    Given "a url dep with no display label"
    repo = StubRepository.new(universes: { "tool" => [version("", digest: "SHA256=t")] })
    resolver = Dev::Deps::Resolver.new(repositories: { url: repo }, schemes: {})

    When "resolving"
    result = resolver.resolve([declaration(name: "tool", integration: :url, group: :app)])

    Then
    result[0].version.nil?
  end

  test "a requirement against a scheme-less integration is refused before the universe is read" do
    Given "a url dep declared with a requirement no channel can evaluate"
    repo = StubRepository.new(universes: { "boost" => [version("")] })
    resolver = Dev::Deps::Resolver.new(repositories: { url: repo }, schemes: {})
    declarations = [
      declaration(name: "boost", integration: :url, group: :app, requirement: "^1.90"),
    ]

    When "resolving"
    resolver.resolve(declarations)

    Then "the address is the whole ask — the declaration is wrong, and the repository was never asked"
    error = raises(Dev::Deps::Resolver::UnsupportedRequirementError)
    error.message.include?("boost: url takes no requirement")
    error.message.include?("^1.90")
    repo.finds.empty?
  end

  test "options against a scheme-less integration are refused the same way" do
    Given
    repo = StubRepository.new(universes: { "boost" => [version("")] })
    resolver = Dev::Deps::Resolver.new(repositories: { url: repo }, schemes: {})
    declarations = [
      declaration(name: "boost", integration: :url, group: :app, options: { "flavour" => "static" }),
    ]

    When
    resolver.resolve(declarations)

    Then
    error = raises(Dev::Deps::Resolver::UnsupportedRequirementError)
    error.message.include?("flavour")
  end

  test "a form the channel's scheme does not support is refused with the channel's reason" do
    Given "a steam dep asking a range"
    repo = StubRepository.new(universes: { "SatisfactoryServer" => [version("26000000", metadata: { "branch" => "public" })] })
    declarations = [
      declaration(name: "SatisfactoryServer", integration: :steam, group: :app, coordinate: Dev::Deps::SteamBranch.new(app: "1690800"),
        requirement: ">= 26000000"),
    ]

    When "resolving"
    resolver_for(:steam, repo, scheme: Dev::Deps::SteamScheme.new).resolve(declarations)

    Then "the refusal names the declaration, the ask and what the channel takes; no universe was read"
    error = raises(Dev::Deps::Resolver::UnsupportedRequirementError)
    error.message.include?("SatisfactoryServer: steam cannot evaluate `>=26000000`")
    error.message.include?("exact buildid")
    repo.finds.empty?
  end

  test "a range over a one-version brew family is refused naming the version there is" do
    Given "a formula brew has one version of"
    repo = StubRepository.new(universes: { "cmake" => [version("3.31.4")] })
    declarations = [declaration(name: "cmake", integration: :brew, group: :app, requirement: "~3.31.0")]

    When "resolving"
    resolver_for(:brew, repo, scheme: Dev::Deps::BrewScheme.new).resolve(declarations)

    Then
    error = raises(Dev::Deps::Resolver::UnsupportedRequirementError)
    error.message.include?("cmake: brew has one version of it, 3.31.4")
  end

  test "a range over a brew family picks the greatest satisfying real version" do
    Given "the llvm family as brew reports it"
    repo = StubRepository.new(universes: { "llvm" => [
      version("21.1.0"),
      version("19.1.7", metadata: { "version_suffix" => "19" }),
      version("18.1.8", metadata: { "version_suffix" => "18" }),
    ] })
    declarations = [
      declaration(name: "llvm", integration: :brew, group: :app, requirement: "~18"),
    ]

    When "resolving"
    result = resolver_for(:brew, repo, scheme: Dev::Deps::BrewScheme.new).resolve(declarations)

    Then "the @18 member, by its real version"
    result[0].version == "18.1.8"
    result[0].metadata["version_suffix"] == "18"
  end

  test "existing manifest shapes resolve to the same pins under the one language" do
    Given "the asks today's manifests make: a bare brew formula, a brew family member, an exact ruby, a gh tag, a gem range"
    brew_repo = StubRepository.new(universes: {
      "cmake" => [version("3.31.4")],
      "python" => [version("3.13.1"), version("3.12.8", metadata: { "version_suffix" => "3.12" })],
    })
    ruby_repo = StubRepository.new(universes: { "ruby" => [version("4.0.5"), version("4.0.6")] })
    gh_repo = StubRepository.new(universes: { "UnrealEngine" => [version("5.6.0-css-80"), version("5.6.1-css-83")] })
    gem_repo = StubRepository.new(universes: { "rake" => [version("12.3.3"), version("13.3.1")] })
    resolver = Dev::Deps::Resolver.new(
      repositories: { brew: brew_repo, python: brew_repo, ruby: ruby_repo, gh: gh_repo, bundler: gem_repo },
      schemes: {
        brew: Dev::Deps::BrewScheme.new, python: Dev::Deps::BrewScheme.new, ruby: Dev::Deps::GemScheme.new,
        gh: Dev::Deps::TagScheme.new, bundler: Dev::Deps::GemScheme.new,
      },
    )
    declarations = [
      declaration(name: "cmake", integration: :brew),
      declaration(name: "python", integration: :python, requirement: "~3.12"),
      declaration(name: "ruby", integration: :ruby, requirement: "= 4.0.6", coordinate: Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")),
      declaration(name: "UnrealEngine", integration: :gh, requirement: "= 5.6.1-css-83", coordinate: Dev::Deps::RepoSlug.new(slug: "satisfactorymodding/UnrealEngine")),
      declaration(name: "rake", integration: :bundler, requirement: "^13.0"),
    ]

    When "resolving"
    result = resolver.resolve(declarations)

    Then
    result.map { |d| [d.name, d.version] }.sort == [
      ["UnrealEngine", "5.6.1-css-83"],
      ["cmake", "3.31.4"],
      ["python", "3.12.8"],
      ["rake", "13.3.1"],
      ["ruby", "4.0.6"],
    ]
  end

  test "a revision ask dispatches to at — no universe query, no scheme" do
    Given "a repository with an addressable space and a revision-pinned declaration"
    sha = "ee3042f8b0279856061f91069a487e4ed6f69475"
    repo = StubRepository.new(addressed: {
      sha => version(sha, metadata: { "repo" => "https://github.com/d3mlabs/opencell" }),
    })
    declarations = [
      declaration(name: "opencell", integration: :cmake, group: :build,
        coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/d3mlabs/opencell"), revision: sha,
        materialization: { "cmake_targets" => ["opencell"] }),
    ]

    When "resolving"
    result = resolver_for(:cmake, repo).resolve(declarations)

    Then "the pin is minted straight from the lifted address, materialization merged as usual"
    repo.finds.empty?
    repo.ats == [{ id: Dev::Deps::PackageAddress.new(integration: :cmake, name: "opencell",
      coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/d3mlabs/opencell")),
                   revision: sha }]
    result.size == 1
    result[0].version == sha
    result[0].metadata["repo"] == "https://github.com/d3mlabs/opencell"
    result[0].metadata["cmake_targets"] == ["opencell"]
  end

  test "a revision ask against an integration with no continuous space fails loudly" do
    Given "a revision pin on a repository that only enumerates"
    repo = StubRepository.new(universes: { "llvm" => [version("18.1.8")] })
    declarations = [declaration(name: "llvm", integration: :brew, group: :build, revision: "18")]

    When "resolving"
    resolver_for(:brew, repo).resolve(declarations)

    Then "the repository's refusal propagates — no silent fallback to find"
    raises Dev::Deps::Repository::NoAddressableSpaceError
  end

  test "raises ConflictingDeclarationError when one name is pinned at two revisions" do
    Given "the same dep addressed at two commits"
    repo = StubRepository.new(universes: { "opencell" => [version("a" * 40)] })
    declarations = [
      declaration(name: "opencell", integration: :cmake, group: :app, revision: "a" * 40),
      declaration(name: "opencell", integration: :cmake, group: :test, revision: "b" * 40),
    ]

    When "resolving"
    resolver_for(:cmake, repo).resolve(declarations)

    Then "two addresses cannot both be the pin"
    raises Dev::Deps::Resolver::ConflictingDeclarationError
  end

  test "raises ConflictingDeclarationError when one name carries two materializations" do
    Given "the same dep declared with two asset globs"
    repo = StubRepository.new(universes: { "engine" => [version("5.8.0")] })
    declarations = [
      declaration(name: "engine", integration: :gh, group: :app, materialization: { "asset_pattern" => "*-a.tar" }),
      declaration(name: "engine", integration: :gh, group: :test, materialization: { "asset_pattern" => "*-b.tar" }),
    ]

    When "resolving"
    resolver_for(:gh, repo).resolve(declarations)

    Then "one row's materialization must not win silently"
    raises Dev::Deps::Resolver::ConflictingDeclarationError
  end

  test "rejects versions that do not publish every named target (dev#838)" do
    Given "the latest version dropped the Linux server"
    windows = Dev::Deps::Artifact.new(uri: "https://x/win.zip", digest: "SHA256=w")
    repo = StubRepository.new(universes: {
      "SML" => [
        sml_version("3.12.0"),
        version("3.13.0", platforms: ["Windows"], artifacts: { "Windows" => windows }, targets: { "SML-win64" => "Windows" }),
      ],
    })
    declarations = [
      declaration(name: "SML", integration: :ficsit, group: :app, targets: ["SML-server-linux64"], requirement: "^3.0"),
    ]

    When "resolving"
    result = resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then "the older version that still publishes the target wins"
    result[0].version == "3.12.0"
  end

  test "a named target no version publishes is a NoSatisfyingVersionError naming the targets asked (dev#838)" do
    Given "a mod with no macOS build, asked for one"
    repo = StubRepository.new(universes: { "SML" => [sml_version] })
    declarations = [declaration(name: "SML", integration: :ficsit, group: :app, targets: ["SML-macos"], requirement: "^3.0")]

    When "resolving"
    resolver_for(:ficsit, repo, scheme: Dev::Deps::SemverScheme.new).resolve(declarations)

    Then
    e = raises Dev::Deps::Resolver::NoSatisfyingVersionError
    e.message == "no version of SML satisfies `^3.0` publishing SML-macos (universe: 1 version(s); 3.12.0 publishes SML-win64, SML-server-linux64)"
  end

  test "targets named on a publisher whose variants are not dev targets find nothing to lock (dev#838)" do
    Given "a brew-shaped version — bottle tags, no targets — asked for a dev target"
    artifacts = { "arm64_tahoe" => Dev::Deps::Artifact.new(uri: "https://ghcr.io/m", digest: "SHA256=m") }
    repo = StubRepository.new(universes: { "cmake" => [version("4.4.4", platforms: ["arm64_tahoe"], artifacts: artifacts)] })
    declarations = [declaration(name: "cmake", integration: :brew, group: :build, targets: ["cmake-macos"])]

    When "resolving"
    resolver_for(:brew, repo).resolve(declarations)

    Then
    e = raises Dev::Deps::Resolver::NoSatisfyingVersionError
    e.message == "no version of cmake satisfies any version publishing cmake-macos (universe: 1 version(s); 4.4.4 publishes no targets)"
  end

  test "an addressed version that does not publish a named target is refused too — the author's address does not skip the row's targets (dev#838)" do
    Given "a revision lifted straight to a version publishing the client alone"
    windows = Dev::Deps::Artifact.new(uri: "https://x/win.zip", digest: "SHA256=w")
    lifted = version("abc", platforms: ["Windows"], artifacts: { "Windows" => windows }, targets: { "SML-win64" => "Windows" })
    repo = StubRepository.new(addressed: { "a" * 40 => lifted })
    declarations = [
      declaration(name: "SML", integration: :gh, group: :app, revision: "a" * 40, targets: ["SML-server-linux64"],
        coordinate: Dev::Deps::RepoSlug.new(slug: "satisfactorymodding/SML")),
    ]

    When "resolving"
    resolver_for(:gh, repo).resolve(declarations)

    Then
    e = raises Dev::Deps::Resolver::NoSatisfyingVersionError
    e.message == "SML abc publishes no SML-server-linux64 (it publishes SML-win64)"
  end

  test "records every published platform when the declaration names none — the lock describes the universe, not its writer" do
    Given "a brew-shaped version: one bottle per platform, declared with no platform and no target"
    artifacts = {
      "arm64_tahoe" => Dev::Deps::Artifact.new(uri: "https://ghcr.io/v2/homebrew/core/cmake/blobs/sha256:m", digest: "SHA256=m"),
      "x86_64_linux" => Dev::Deps::Artifact.new(uri: "https://ghcr.io/v2/homebrew/core/cmake/blobs/sha256:l", digest: "SHA256=l"),
    }
    repo = StubRepository.new(universes: {
      "cmake" => [version("4.4.4", platforms: ["arm64_tahoe", "x86_64_linux"], artifacts: artifacts)],
    })
    declarations = [declaration(name: "cmake", integration: :brew, group: :build)]

    When "resolving"
    result = resolver_for(:brew, repo).resolve(declarations)

    Then "the pin's platforms block carries every bottle, keyed by brew's tags, each with its URL for audit — a bottle tag is no dev target; no single hash, no target"
    result[0].metadata["platforms"] == {
      "arm64_tahoe" => { "hash" => "SHA256=m", "link" => "https://ghcr.io/v2/homebrew/core/cmake/blobs/sha256:m" },
      "x86_64_linux" => { "hash" => "SHA256=l", "link" => "https://ghcr.io/v2/homebrew/core/cmake/blobs/sha256:l" },
    }
    !result[0].metadata.key?("targets")
    result[0].hash.nil?
    !result[0].metadata.key?("target")
  end

  test "keeps the single default artifact as the pin's hash — a version with no platforms has one target (url-style)" do
    Given "a url-shaped version: no platforms, one default artifact, nothing declared"
    artifact = Dev::Deps::Artifact.new(uri: "https://x/tool.tar.gz", digest: "SHA256=t")
    repo = StubRepository.new(universes: {
      "tool" => [version("", digest: "SHA256=t", artifacts: { "default" => artifact }, metadata: { "version_label" => "1.0" })],
    })
    declarations = [declaration(name: "tool", integration: :url, group: :build)]

    When "resolving"
    result = resolver_for(:url, repo).resolve(declarations)

    Then "the digest is the hash and no platforms block appears"
    result[0].hash == "SHA256=t"
    !result[0].metadata.key?("platforms")
  end

  test "leaves artifact-less pins unprojected — the version digest is the hash" do
    Given "a dep whose version carries a digest but no artifacts (brew-style)"
    repo = StubRepository.new(universes: { "cmake" => [version("3.31.4", digest: "SHA256=abc")] })
    declarations = [declaration(name: "cmake", integration: :brew, group: :build)]

    When "resolving"
    result = resolver_for(:brew, repo).resolve(declarations)

    Then
    result[0].hash == "SHA256=abc"
    !result[0].metadata.key?("platforms")
  end

  test "an empty chosen version string becomes a nil pin version" do
    Given "a versionless universe (brew cask style)"
    repo = StubRepository.new(universes: { "docker" => [version("", metadata: { "cask" => true })] })
    declarations = [declaration(name: "docker", integration: :brew, group: :app)]

    When "resolving"
    result = resolver_for(:brew, repo).resolve(declarations)

    Then
    result[0].version.nil?
    result[0].metadata["cask"] == true
  end

  test "a repository that cannot report its universe fails the resolution as it failed: the universe may hold what this host cannot see" do
    Given "a registry that refuses one declaration and answers the next"
    denied = Dev::Deps::OciRepository::AccessDeniedError.new("the registry refused gh's token")
    repo = StubRepository.new(universes: { "clang-format" => [version("18.1.8")] })
    repo.define_singleton_method(:find) { |id| id.name == "floor" ? raise(denied) : super(id) }
    declarations = [
      declaration(name: "floor", integration: :cmake, group: :app, coordinate: Dev::Deps::GitRemote.new(url: "https://example.com/floor.git")),
      declaration(name: "clang-format", integration: :cmake, group: :app),
    ]

    When "resolving"
    error = assert_raises(Dev::Deps::OciRepository::AccessDeniedError) { resolver_for(:cmake, repo).resolve(declarations) }

    Then "the repository's own error, untouched"
    error.equal?(denied)
  end

  test "a package the universe has no entry for is the repository's PackageNotFoundError" do
    Given "a declaration nothing in the universe answers"
    repo = StubRepository.new(universes: {})
    declarations = [declaration(name: "ghost", integration: :cmake, group: :app)]

    When "resolving"
    error = assert_raises(Dev::Deps::Repository::PackageNotFoundError) { resolver_for(:cmake, repo).resolve(declarations) }

    Then
    error.message.include?("ghost")
  end

  test "refresh! brings up the universes the declarations resolve against, once each, and no other; a universe read live has nothing to refresh" do
    Given "two declarations of one integration, one of another, one read live (the base repository), and an integration nobody declares"
    brew_repo = typed_mock(Dev::Deps::Repository)
    pip_repo = typed_mock(Dev::Deps::Repository)
    idle_repo = typed_mock(Dev::Deps::Repository)
    resolver = Dev::Deps::Resolver.new(
      repositories: { brew: brew_repo, pip: pip_repo, cmake: StubRepository.new, gh: idle_repo },
      schemes: {},
    )

    When "refreshing"
    resolver.refresh!([
      declaration(name: "cmake", integration: :brew), declaration(name: "ninja", integration: :brew),
      declaration(name: "black", integration: :pip), declaration(name: "boost", integration: :cmake),
    ])

    Then
    1 * brew_repo.refresh!
    1 * pip_repo.refresh!
    0 * idle_repo.refresh!
  end

  # -- the needs walk: an integration's tooling, as dev's lock carries it, into the project lock (ADR-0011, dev#911) --

  # A pin of dev's own lock: what an integration's tooling group holds.
  def carried(name, integration:, version:, environments: nil, metadata: {}, source: nil, hash: nil)
    placement = environments ? { "environments" => Dev::Deps::Environment.serialize(environments) } : {}
    Dev::Deps::Dependency.new(name:, integration:, group: :tooling, version:, hash:, source:, metadata: metadata.merge(placement))
  end

  # A resolver over two integrations — :xcode (a tool the project declares)
  # and :brew (what xcode's tooling is) — with the given needs table. The
  # brew universe carries a newer xcodes than dev's lock, so a need that
  # resolved instead of being carried would show.
  def needs_resolver(needs:, brew_universe: { "xcodes" => [version("9.9.9")] })
    xcode_repo = StubRepository.new(universes: { "Xcode" => [version("26.1.1")] })
    brew_repo = StubRepository.new(universes: brew_universe)
    resolver = Dev::Deps::Resolver.new(
      repositories: { xcode: xcode_repo, brew: brew_repo },
      schemes: { xcode: PassthroughScheme.new, brew: PassthroughScheme.new },
      needs: needs,
    )
    [resolver, brew_repo]
  end

  XCODES = { "tap_commit" => "3a5de1d", "format" => "source", "platforms" => { "arm64_tahoe" => { "hash" => "SHA256=782c" } } }.freeze

  test "an integration's need lands in the lock as the pin dev carries — version, source, facts — in the using declaration's scope, with provenance; no universe is asked" do
    Given "dev's lock carries xcodes 2.2.1, and the project uses xcode in a scoped group"
    needs = { xcode: [carried("xcodes", integration: :brew, version: "2.2.1", source: "homebrew/core@3a5de1d", metadata: XCODES)] }
    declarations = [declaration(name: "Xcode", integration: :xcode, group: :editor, environment: DARWIN)]
    resolver, brew_repo = needs_resolver(needs:)

    When "resolving"
    result = resolver.resolve(declarations)

    Then "xcodes is a brew pin in the editor group at dev's version, placed where the project placed xcode, needed_by xcode"
    xcodes = result.find { |d| d.name == "xcodes" }
    xcodes.integration == :brew
    xcodes.group == :editor
    xcodes.version == "2.2.1"
    xcodes.source == "homebrew/core@3a5de1d"
    xcodes.metadata == XCODES.merge("environments" => { "host" => ["darwin"] })
    xcodes.admissions == [Dev::Deps::Admission::ByNeed.new(integration: :xcode)]
    xcodes.rule.nil?
    result.find { |d| d.name == "Xcode" }.admissions == []
    brew_repo.finds == []
  end

  test "a need's own placement narrows the using scope; a disjoint placement drops the need" do
    Given "a need dev placed in #{need_env.inspect}, used from a declaration placed in #{using_env.inspect}"
    needs = { xcode: [carried("xcodes", integration: :brew, version: "2.2.1", environments: need_env && [need_env])] }
    declarations = [declaration(name: "Xcode", integration: :xcode, environment: using_env)]

    When "resolving"
    result = needs_resolver(needs:)[0].resolve(declarations)

    Then "the pin carries the intersection, or does not exist"
    xcodes = result.find { |d| d.name == "xcodes" }
    [xcodes&.environments, xcodes.nil?] == [expected, dropped]

    Where
    need_env | using_env | expected     | dropped
    DARWIN   | nil       | Set[DARWIN]  | false
    nil      | DARWIN    | Set[DARWIN]  | false
    DARWIN   | DARWIN    | Set[DARWIN]  | false
    nil      | nil       | nil          | false
    DARWIN   | LINUX     | nil          | true
  end

  test "a need dev holds in several environments is held under the use in each the use admits" do
    Given "a tool dev placed on both hosts, used from a declaration on one, and from a universal one"
    needs = { xcode: [carried("xcodes", integration: :brew, version: "2.2.1", environments: [DARWIN, LINUX])] }

    Expect
    needs_resolver(needs:)[0].resolve([declaration(name: "Xcode", integration: :xcode, environment: LINUX)])
      .find { |d| d.name == "xcodes" }.environments == Set[LINUX]
    needs_resolver(needs:)[0].resolve([declaration(name: "Xcode", integration: :xcode)])
      .find { |d| d.name == "xcodes" }.environments == Set[DARWIN, LINUX]
  end

  test "a project that declares the needed tool itself takes over its version: its row resolves, one pin, provenance kept" do
    Given "the project declares brew xcodes itself, in its own group, and uses xcode"
    needs = { xcode: [carried("xcodes", integration: :brew, version: "2.2.1")] }
    declarations = [
      declaration(name: "xcodes", integration: :brew, group: :build),
      declaration(name: "Xcode", integration: :xcode, group: :editor),
    ]
    resolver, brew_repo = needs_resolver(needs:)

    When "resolving"
    result = resolver.resolve(declarations)

    Then "one xcodes pin, at the project's resolution in the project's scope, still marked as needed by xcode"
    result.count { |d| d.name == "xcodes" } == 1
    xcodes = result.find { |d| d.name == "xcodes" }
    xcodes.group == :build
    xcodes.version == "9.9.9"
    xcodes.admissions == [Dev::Deps::Admission::ByNeed.new(integration: :xcode)]
    brew_repo.finds.size == 1
  end

  test "a need shared by two integrations is one pin admitted by both, sorted" do
    Given "xcode and a custom integration both need the same formula, as dev carries it"
    xcodes = carried("xcodes", integration: :brew, version: "2.2.1")
    needs = { xcode: [xcodes], zz_tool: [xcodes] }
    resolver = Dev::Deps::Resolver.new(
      repositories: {
        xcode: StubRepository.new(universes: { "Xcode" => [version("26.1.1")] }),
        zz_tool: StubRepository.new(universes: { "thing" => [version("1")] }),
        brew: StubRepository.new,
      },
      schemes: {},
      needs: needs,
    )
    declarations = [
      declaration(name: "thing", integration: :zz_tool),
      declaration(name: "Xcode", integration: :xcode),
    ]

    When "resolving"
    result = resolver.resolve(declarations)

    Then
    result.count { |d| d.name == "xcodes" } == 1
    result.find { |d| d.name == "xcodes" }.admissions == %i[xcode zz_tool].map { |integration| Dev::Deps::Admission::ByNeed.new(integration:) }
  end

  test "needs chain: a needed pin's own integration may itself have needs" do
    Given "a custom integration needing an xcode pin, whose integration needs the xcodes formula"
    needs = {
      custom: [carried("Xcode", integration: :xcode, version: "26.1.1")],
      xcode: [carried("xcodes", integration: :brew, version: "2.2.1")],
    }
    resolver = Dev::Deps::Resolver.new(
      repositories: {
        custom: StubRepository.new(universes: { "thing" => [version("1")] }),
        xcode: StubRepository.new,
        brew: StubRepository.new,
      },
      schemes: {},
      needs: needs,
    )

    When "resolving a project that uses only the custom integration"
    result = resolver.resolve([declaration(name: "thing", integration: :custom, group: :tools)])

    Then "all three pins exist, in the tools group, each need pointing at its user"
    result.map(&:name).sort == ["Xcode", "thing", "xcodes"]
    result.map(&:group).uniq == [:tools]
    result.find { |d| d.name == "Xcode" }.admissions == [Dev::Deps::Admission::ByNeed.new(integration: :custom)]
    result.find { |d| d.name == "xcodes" }.admissions == [Dev::Deps::Admission::ByNeed.new(integration: :xcode)]
  end

  test "an integration nobody uses contributes no pins" do
    Given "a needs table for xcode, and a project that never declares xcode"
    needs = { xcode: [carried("xcodes", integration: :brew, version: "2.2.1")] }
    declarations = [declaration(name: "jq", integration: :brew)]

    When "resolving"
    result = needs_resolver(needs:, brew_universe: { "jq" => [version("1.7")] })[0].resolve(declarations)

    Then
    result.map(&:name) == ["jq"]
  end

  test "a pin's environments are the union over the rows that declare it; a universal row makes it universal (dev#875)" do
    Given "one package declared in #{rows.size} row(s)"
    repo = StubRepository.new(universes: { "zstd" => [version("1.5.7")] })
    declarations = rows.map { |environment| declaration(name: "zstd", integration: :brew, environment:) }

    When
    pin = resolver_for(:brew, repo).resolve(declarations).fetch(0)

    Then "the lock's environments block is the union, absent for a universal pin"
    pin.metadata["environments"] == recorded
    pin.environments == (recorded && Set.new(rows.compact))

    Where
    rows                          | recorded
    [nil]                         | nil
    [LINUX_IMAGE]                 | { "image" => ["app-linux"] }
    [LINUX_IMAGE, DARWIN]         | { "host" => ["darwin"], "image" => ["app-linux"] }
    [DARWIN, LINUX_IMAGE, DARWIN] | { "host" => ["darwin"], "image" => ["app-linux"] }
    [LINUX_IMAGE, nil]            | nil
  end

  test "a transitive dependency is held wherever a row that pulls it in is held, whichever row the walk reached first" do
    Given "two rows of one package in two environments; the package depends on a second"
    repo = StubRepository.new(universes: {
      "app" => [version("1.0", dependencies: [edge("lib", nil, integration: :brew)])],
      "lib" => [version("2.0")],
    })
    declarations = [
      declaration(name: "app", integration: :brew, environment: LINUX_IMAGE),
      declaration(name: "app", integration: :brew, environment: DARWIN),
    ]

    When
    pins = resolver_for(:brew, repo).resolve(declarations)

    Then "both pins are held in both environments"
    pins.map(&:name) == ["app", "lib"]
    pins.map(&:environments).uniq == [Set[LINUX_IMAGE, DARWIN]]
  end

  test "one package in two blocks with two specs is one conflict: the rows must agree to be one pin" do
    Given
    repo = StubRepository.new(universes: { "zstd" => [version("1.5.7"), version("1.5.6")] })
    declarations = [
      declaration(name: "zstd", integration: :brew, requirement: "1.5.7", environment: LINUX_IMAGE),
      declaration(name: "zstd", integration: :brew, requirement: "1.5.6", environment: DARWIN),
    ]

    When
    resolver_for(:brew, repo).resolve(declarations)

    Then
    raises Dev::Deps::Resolver::ConflictingDeclarationError
  end
end

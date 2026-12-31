# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/carry"
require "dev/deps/declaration"
require "dev/deps/dependency_target"
require "dev/deps/package_address"
require "dev/deps/package_id"
require "dev/deps/requirement"
require "dev/deps/scope"
require "dev/deps/scoped_declaration"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ScopedDeclarationTest < Minitest::Test
  def atom(name: "boost", integration: :cmake, requirement: nil, options: {})
    Dev::Deps::Declaration.new(
      name:, integration:, requirement: requirement || Dev::Deps::Requirement::Any.new, options:,
    )
  end

  test "marries a declaration to the context it resolves under" do
    Given "an atom and an explicit scope"
    scope = Dev::Deps::Scope.new(group: :build, environment: Dev::Deps::Environment::Host.new(os: :darwin), env: "ci")
    scoped = Dev::Deps::ScopedDeclaration.new(declaration: atom, scope: scope)

    Expect "both halves are reachable and distinct"
    scoped.declaration == atom
    scoped.scope == scope
  end

  test "delegates the atom's facts for call-site ergonomics" do
    Given "a scoped declaration"
    scoped = Dev::Deps::ScopedDeclaration.new(
      declaration: atom(
        name: "SML", integration: :ficsit, requirement: Dev::Deps::Requirement.parse("^3.6"), options: { "target" => "Windows" },
      ),
    )

    Expect "name/integration/requirement/options read through to the atom"
    scoped.name == "SML"
    scoped.integration == :ficsit
    scoped.requirement == Dev::Deps::Requirement.parse("^3.6")
    scoped.options == { "target" => "Windows" }
  end

  test "defaults to the default scope, every published target, no materialization, no carry" do
    Given "a scoped declaration with only an atom"
    scoped = Dev::Deps::ScopedDeclaration.new(declaration: atom)

    Expect
    scoped.scope == Dev::Deps::Scope.new
    scoped.targets == []
    scoped.materialization == {}
    scoped.carries == []
    !scoped.carries?(Dev::Deps::Carry::Workflows)
  end

  test "carries what the row acknowledges carrying out of its package, frozen, as an axis of equality (dev#1318)" do
    Given "one atom, carrying its workflows and not"
    carrying = Dev::Deps::ScopedDeclaration.new(declaration: atom(name: "ai-flow", integration: :gh), carries: [Dev::Deps::Carry::Workflows])
    consuming = Dev::Deps::ScopedDeclaration.new(declaration: atom(name: "ai-flow", integration: :gh))

    Expect
    carrying.carries == [Dev::Deps::Carry::Workflows]
    carrying.carries.frozen?
    carrying.carries?(Dev::Deps::Carry::Workflows)
    carrying != consuming
  end

  test "carries the targets the row narrows the pin to, in dev's grammar, frozen (dev#838)" do
    Given "a ficsit row naming one of the mod's three targets"
    server = Dev::Deps::DependencyTarget.parse("SML-server-linux64", dependency: "SML")
    scoped = Dev::Deps::ScopedDeclaration.new(declaration: atom(name: "SML", integration: :ficsit), targets: [server])

    Expect "the targets are readable, typed and immutable"
    scoped.targets == [server]
    scoped.targets.frozen?
  end

  test "targets are an axis, not an ask: they participate in equality (dev#838)" do
    Given "one atom narrowed to two different targets"
    a = Dev::Deps::ScopedDeclaration.new(declaration: atom(name: "SML"), targets: [Dev::Deps::DependencyTarget.parse("SML-win64", dependency: "SML")])
    b = Dev::Deps::ScopedDeclaration.new(declaration: atom(name: "SML"), targets: [Dev::Deps::DependencyTarget.parse("SML-server-win64", dependency: "SML")])

    Expect
    a != b
  end

  test "carries install instructions as materialization, frozen" do
    Given "a row with an asset glob and a build recipe"
    scoped = Dev::Deps::ScopedDeclaration.new(
      declaration: atom(
        name: "UnrealEngine", integration: :gh, requirement: Dev::Deps::Requirement::Exact.new(version: "5.6.1-css-83"),
      ),
      materialization: { "asset_pattern" => "*.tar.zst.*", "build" => "make install" },
    )

    Expect "materialization is readable and immutable"
    scoped.materialization == { "asset_pattern" => "*.tar.zst.*", "build" => "make install" }
    scoped.materialization.frozen?
  end

  test "materialization participates in equality — disagreeing asset globs are different asks" do
    Given "one atom materialized from two asset globs"
    a = Dev::Deps::ScopedDeclaration.new(declaration: atom, materialization: { "asset_pattern" => "*-a.tar" })
    b = Dev::Deps::ScopedDeclaration.new(declaration: atom, materialization: { "asset_pattern" => "*-b.tar" })

    Expect
    a != b
  end

  test "delegates the atom's coordinate" do
    Given "a scoped declaration over a git-backed atom"
    scoped = Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(
        name: "fmt", integration: :cmake, coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt"),
      ),
    )

    Expect
    scoped.coordinate == Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt")
  end

  test "delegates the atom's revision" do
    Given "a scoped declaration over a revision-pinned atom"
    scoped = Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(
        name: "opencell", integration: :cmake,
        coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/d3mlabs/opencell"), revision: "a" * 40,
      ),
    )

    Expect
    scoped.revision == "a" * 40
  end

  test "is value-equal across independently built compositions" do
    Given "two scoped declarations from the same parts"
    a = Dev::Deps::ScopedDeclaration.new(declaration: atom, scope: Dev::Deps::Scope.new(group: :test))
    b = Dev::Deps::ScopedDeclaration.new(declaration: atom, scope: Dev::Deps::Scope.new(group: :test))

    Expect
    a == b
    { a => 1 }.key?(b)
  end

  test "scope participates in equality — same ask, different context, different value" do
    Given "one atom under two scopes"
    a = Dev::Deps::ScopedDeclaration.new(declaration: atom, scope: Dev::Deps::Scope.new(group: :app))
    b = Dev::Deps::ScopedDeclaration.new(declaration: atom, scope: Dev::Deps::Scope.new(group: :test))

    Expect
    a != b
  end

  test "is not a Declaration — composition keeps context off the facts side" do
    Given "a scoped declaration"
    scoped = Dev::Deps::ScopedDeclaration.new(declaration: atom)

    Expect "it never passes an is_a?(Declaration) gate"
    !scoped.is_a?(Dev::Deps::Declaration)
  end

  test "with_scope re-homes the same ask under another context, keeping everything but the scope" do
    Given "a fully-dressed scoped declaration"
    linux = Dev::Deps::DependencyTarget.parse("boost-linux64", dependency: "boost")
    original = Dev::Deps::ScopedDeclaration.new(
      declaration: atom, scope: Dev::Deps::Scope.new(group: :app), targets: [linux],
      materialization: { "asset_pattern" => "boost-*.zip" }, carries: [Dev::Deps::Carry::Workflows],
    )
    target_scope = Dev::Deps::Scope.new(group: :editor, environment: Dev::Deps::Environment::Host.new(os: :darwin))

    When "re-scoping"
    rescoped = original.with_scope(target_scope)

    Then "only the scope changed; the original is untouched"
    rescoped.scope == target_scope
    rescoped.declaration == atom
    rescoped.targets == [linux]
    rescoped.materialization == { "asset_pattern" => "boost-*.zip" }
    rescoped.carries == [Dev::Deps::Carry::Workflows]
    original.scope == Dev::Deps::Scope.new(group: :app)
  end

  test "id is the package declared; address is where its repository reads it — the id at the declared coordinate" do
    Given "a declaration with a coordinate and a registry-backed one"
    gh = Dev::Deps::ScopedDeclaration.new(declaration: Dev::Deps::Declaration.new(
      name: "ai-flow", integration: :gh, requirement: Dev::Deps::Requirement::Any.new, coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow"),
    ))
    pip = Dev::Deps::ScopedDeclaration.new(declaration: atom(name: "numpy", integration: :pip))

    Expect
    gh.id == Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow")
    gh.address == Dev::Deps::PackageAddress.new(integration: :gh, name: "ai-flow", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow"))
    pip.address == Dev::Deps::PackageAddress.new(integration: :pip, name: "numpy")
    pip.address.id == pip.id
  end
end

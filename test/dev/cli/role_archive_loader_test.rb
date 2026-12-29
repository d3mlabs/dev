# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "tmpdir"
require "dev/cli/role_archive_loader"
require "dev/deps/dependency"
require "dev/runner_group_contract"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Cli::RoleArchiveLoaderTest < Minitest::Test
  REVIEWER_LABELS = %w[ai-ask ai-edit ai-split ai-build ai-learn].freeze
  REVIEWER = Dev::RunnerRole::Address.parse("ai-flow:reviewer")
  ORCHESTRATOR = Dev::RunnerRole::Address.parse("ai-flow:orchestrator")

  # The role files as ai-flow's `ai-flow-roles` target stages them: each
  # the role's mapping as its dev.yml declares it, nothing about placement.
  REVIEWER_YML = <<~YAML
    labels: [ai-ask, ai-edit, ai-split, ai-build, ai-learn]
    confined: true
  YAML
  ORCHESTRATOR_YML = <<~YAML
    labels: [ai-orchestrator]
  YAML

  class << self
    # The fleet's pin of the project the archive came from.
    def gh_pin(name = "ai-flow", version: "v1.3.0", repo: "d3mlabs/ai-flow", integration: :gh)
      Dev::Deps::Dependency.new(name: name, integration: integration, group: :app, version: version, hash: nil, metadata: { "repo" => repo })
    end

    # The archive as the gh integration unpacks it: one file per role at the root.
    def unpacked(files)
      tree = Pathname.new(Dir.mktmpdir("roles-archive-"))
      files.each { |name, text| tree.join(name).write(text) }
      tree
    end
  end

  def gh_pin(...)
    self.class.gh_pin(...)
  end

  def unpacked(files)
    self.class.unpacked(files)
  end

  test "a role is read from <tree>/<name>.yml, addressed by the pin at its version and bound to the pin's repo — the role a dev.yml read gives" do
    Given "ai-flow-roles unpacked, pinned at v1.3.0 from d3mlabs/ai-flow"
    tree = unpacked("reviewer.yml" => REVIEWER_YML, "orchestrator.yml" => ORCHESTRATOR_YML)

    When
    read = build_loader.read(REVIEWER, tree: tree, pin: gh_pin)

    Then "the address carries the version pinned, the repo and version are the pin's, the declaration the file's; " \
      "it binds as the repo's role at the pinned series, with no group of its own until a pool places it"
    read.address == Dev::RunnerRole::Address.parse("ai-flow:reviewer@1.3.0")
    read.repo == "d3mlabs/ai-flow"
    read.ref == "1.3.0"
    read.version == "1.3.0"
    read.declaration.labels == REVIEWER_LABELS
    read.declaration.confinement.confined?
    read.declaration.group.nil?
    read.bind.declared?
    read.bind.address == Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:reviewer")
    read.bind.version == "1.3.0"
    read.bind.group.nil?
    read.bind.placement_notice.nil?
    read.as_referenced.referenced?

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a version the pin spells without the tag prefix is read as is" do
    Given
    tree = unpacked("reviewer.yml" => REVIEWER_YML)

    When
    read = build_loader.read(REVIEWER, tree: tree, pin: gh_pin(version: "1.3.0"))

    Then
    read.address.ref == "1.3.0"
    read.version == "1.3.0"

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a role file still carrying its group reads as the dev.yml would: bound with the group, the placement notice to print" do
    Given
    tree = unpacked("orchestrator.yml" => "labels: [ai-orchestrator]\ngroup: { name: ai-orchestrator, visibility: all }\n")

    When
    role = build_loader.read(ORCHESTRATOR, tree: tree, pin: gh_pin).bind

    Then
    role.group == Dev::RunnerGroupContract.new(name: "ai-orchestrator", visibility: Dev::RunnerGroupContract::ALL)
    role.placement_notice.include?("declares `group: { name: ai-orchestrator, visibility: all }`")

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a role the archive does not publish is refused naming the archive, the version and what it does publish" do
    Given
    tree = unpacked("reviewer.yml" => REVIEWER_YML, "orchestrator.yml" => ORCHESTRATOR_YML, "README.md" => "not a role\n")

    When
    build_loader.read(Dev::RunnerRole::Address.parse("ai-flow:farm"), tree: tree, pin: gh_pin)

    Then
    error = raises Dev::Cli::RoleArchiveLoader::NotPublishedError
    error.message.include?("ai-flow's roles archive at v1.3.0 publishes no runner role 'farm' (no farm.yml in #{tree})")
    error.message.include?("it publishes: orchestrator, reviewer")

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a tree that is #{what} is refused as publishing no role, asking whether it is the unpacked archive" do
    Given "an unpacked dir, and the tree as #{what}: the dir itself, or the entry under it the leaf names"
    unpacked_dir = unpacked(files)
    tree = leaf ? unpacked_dir.join(leaf) : unpacked_dir

    When
    build_loader.read(REVIEWER, tree: tree, pin: gh_pin)

    Then
    error = raises Dev::Cli::RoleArchiveLoader::NotPublishedError
    error.message.include?("publishes no runner role 'reviewer'")
    error.message.include?("no role (is #{tree} the unpacked archive?)")

    Cleanup
    FileUtils.rm_rf(unpacked_dir)

    Where
    what            | files                                  | leaf
    "empty"         | {}                                     | nil
    "not there"     | {}                                     | "gone"
    "a file's"      | { "ai-flow-roles-1.3.0.zip" => "PK" }  | "ai-flow-roles-1.3.0.zip"
  end

  test "a role file that is #{what} is refused as not a declaration" do
    Given
    tree = unpacked("reviewer.yml" => text)

    When
    build_loader.read(REVIEWER, tree: tree, pin: gh_pin)

    Then
    error = raises Dev::Cli::RoleArchiveLoader::NotADeclarationError
    error.message.include?(fragment)

    Cleanup
    FileUtils.rm_rf(tree)

    Where
    what                                  | text                            | fragment
    "a reference to another project"      | "from: d3mlabs/upstream\n"      | "references another project's role (from d3mlabs/upstream) — a roles archive publishes declarations alone; the role is d3mlabs/upstream:reviewer's to publish"
    "a list"                              | "- ai-ask\n"                    | "is not a runner role — one role's mapping (labels:, confined:)"
    "a scalar"                            | "reviewer\n"                    | "is not a runner role"
    "empty"                               | ""                              | "is not a runner role"
  end

  test "a malformed role file surfaces as the grammar's refusal, naming the role" do
    Given
    tree = unpacked("reviewer.yml" => "labels: ai-ask\n")

    When
    build_loader.read(REVIEWER, tree: tree, pin: gh_pin)

    Then
    error = raises Dev::Cli::RunnerRoleParser::RunnerRoleError
    error.message.include?("`reviewer` needs a `labels:` list")

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a pin of another project than the address names is refused before anything is read" do
    Given
    tree = unpacked("reviewer.yml" => REVIEWER_YML)

    When
    build_loader.read(REVIEWER, tree: tree, pin: gh_pin("dev", repo: "d3mlabs/dev"))

    Then
    error = raises Dev::Cli::RoleArchiveLoader::PinMismatchError
    error.message == "runner role 'reviewer' is addressed in ai-flow's roles archive, but the pin handed in is dev's — a pinned role is " \
      "read from the pin its address names"

    Cleanup
    FileUtils.rm_rf(tree)
  end

  test "a pin that is #{what} binds no role: refused naming the gh row a roles archive is pinned by" do
    Given
    tree = unpacked("reviewer.yml" => REVIEWER_YML)

    When
    build_loader.read(REVIEWER, tree: tree, pin: pin)

    Then
    error = raises Dev::Cli::RoleArchiveLoader::PinMismatchError
    error.message.include?("ai-flow is pinned through #{pin.integration}, not as a gh release of its repo")
    error.message.include?("`gh \"owner/ai-flow\", \"^1\", assets: \"ai-flow-roles-*.zip\"` in dependencies.rb")

    Cleanup
    FileUtils.rm_rf(tree)

    Where
    what                    | pin
    "not a gh pin"          | gh_pin(integration: :brew)
    "a gh pin with no repo" | Dev::Deps::Dependency.new(name: "ai-flow", integration: :gh, group: :app, version: "v1.3.0", hash: nil, metadata: {})
  end

  test "two loaders over the grammar are one" do
    Expect
    build_loader == build_loader
    build_loader.hash == build_loader.hash
  end

  private

  def build_loader
    Dev::Cli::RoleArchiveLoader.new(parser: Dev::Cli::RunnerRoleParser.new)
  end
end

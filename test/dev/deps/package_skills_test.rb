# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_skills"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/dependency"
require "dev/deps/gh_integration"
require "dev/skills"
require "tmpdir"
require "fileutils"

# dev#1026: a package's skills are skills/*/SKILL.md at its root, whatever
# channel installed it. The gem set had that (GemSkills); a pin whose tree
# the store publishes — a dev-released upstream on gh, a steam depot — had
# nowhere to put a skill. One channel per tree integration in the lock
# scans each held pin's tree the way the gem channel scans a gem root.
transform!(RSpock::AST::Transformation)
class Dev::Deps::PackageSkillsTest < Minitest::Test
  REPO = "d3mlabs/ai-flow"

  def gh_pin(name: "ai-flow", version: "1.2.5", repo: REPO)
    Dev::Deps::Dependency.new(
      name: name, integration: :gh, group: :dev, version: version, hash: nil, metadata: { "repo" => repo },
    )
  end

  # Publish a gh pin's tree into a store rooted in the test dir, with the
  # given skills at <tree>/skills/<name>/SKILL.md.
  def publish(store, pin, skills: [], extra: [])
    store.build_tree(Dev::Deps::GhIntegration.tree_key(pin)) do |dir|
      skills.each do |skill|
        (dir / "skills" / skill).mkpath
        (dir / "skills" / skill / "SKILL.md").write("# #{skill}\n")
      end
      extra.each { |path| (dir / path).mkpath }
    end
  end

  def build_materializer(dir)
    Dev::Skills::Materializer.new(
      installer_factory: ->(root) { Dev::Skills::Installer.new(skills_dir: root, tmpdir: File.join(dir, "tmp")) },
    )
  end

  test "a held gh pin's skills are declared as gh/<package>/<skill>, with the pin as provenance" do
    Given "a store holding the lock's ai-flow tree, which ships two skills and an unrelated dir"
    dir = Dir.mktmpdir("dev-package-skills-test-")
    store = Dev::Deps::LocalStore.new(data_root: File.join(dir, "data"), job: nil)
    pin = gh_pin
    tree = publish(store, pin, skills: ["ai-flow", "plan-lifecycle"], extra: ["skills/not-a-skill", "lib"])
    lockfile = Dev::Deps::Lockfile.new([pin])

    When "the gh channel declares its entries"
    channel = Dev::Deps::PackageSkills.tree_channels(project_root: File.join(dir, "repo"), lockfile: lockfile, store: store).fetch(0)
    entries = channel.entries

    Then "one entry per SKILL.md dir, named by the layout, carrying the pin's name and version; the channel is gh, project-scoped"
    channel.name == "gh"
    channel.project_scoped?
    channel.root == Pathname(dir) / "repo" / ".agents" / "skills" / "dev"
    entries.map(&:link_name) == ["gh/ai-flow/ai-flow", "gh/ai-flow/plan-lifecycle"]
    entries.map(&:source) == [tree / "skills" / "ai-flow", tree / "skills" / "plan-lifecycle"]
    entries.map(&:package).uniq == ["ai-flow"]
    entries.map(&:version).uniq == ["1.2.5"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pin whose tree is not in this store declares nothing — no tree here, no skill here" do
    Given "a lock naming a gh pin the store never published"
    dir = Dir.mktmpdir("dev-package-skills-test-")
    store = Dev::Deps::LocalStore.new(data_root: File.join(dir, "data"), job: nil)
    lockfile = Dev::Deps::Lockfile.new([gh_pin])

    When "the gh channel declares its entries"
    channels = Dev::Deps::PackageSkills.tree_channels(project_root: File.join(dir, "repo"), lockfile: lockfile, store: store)

    Then "the channel exists for the lock's integration and declares nothing"
    channels.map(&:name) == ["gh"]
    channels.fetch(0).entries.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "one channel per tree integration the lock pins, in the tree integrations' order; none for a lock without them" do
    Given "a lock with steam and gh pins and a brew pin, and an empty lock"
    dir = Dir.mktmpdir("dev-package-skills-test-")
    store = Dev::Deps::LocalStore.new(data_root: File.join(dir, "data"), job: nil)
    steam = Dev::Deps::Dependency.new(name: "sml", integration: :steam, group: :build, version: "1", hash: nil, metadata: { "app_id" => "1" })
    brew = Dev::Deps::Dependency.new(name: "jq", integration: :brew, group: :dev, version: "1.7", hash: nil, metadata: {})
    mixed = Dev::Deps::Lockfile.new([steam, gh_pin, brew])

    When "building the channels for each"
    for_mixed = Dev::Deps::PackageSkills.tree_channels(project_root: dir, lockfile: mixed, store: store)
    for_empty = Dev::Deps::PackageSkills.tree_channels(project_root: dir, lockfile: Dev::Deps::Lockfile.new([]), store: store)

    Then "gh then steam (the tree integrations' order), brew has no tree channel; the empty lock has none"
    for_mixed.map(&:name) == ["gh", "steam"]
    for_empty.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "materialized, a held pin's skill lands under .agents/skills/dev/gh/<package>/<skill> and goes when the pin leaves the lock" do
    Given "a store holding the ai-flow tree with one skill, and a project"
    dir = Dir.mktmpdir("dev-package-skills-test-")
    store = Dev::Deps::LocalStore.new(data_root: File.join(dir, "data"), job: nil)
    pin = gh_pin
    tree = publish(store, pin, skills: ["ai-flow"])
    project = Pathname(dir) / "repo"
    project.mkpath
    materializer = build_materializer(dir)
    link = project / ".agents" / "skills" / "dev" / "gh" / "ai-flow" / "ai-flow"

    When "materializing with the pin locked, then again with it gone"
    materializer.sync(Dev::Deps::PackageSkills.tree_channels(project_root: project, lockfile: Dev::Deps::Lockfile.new([pin]), store: store))
    linked = link.symlink? && link.readlink == tree / "skills" / "ai-flow"
    gone_channel = Dev::Deps::PackageSkills.new(name: "gh", root: Dev::Skills::Layout.project_root(project), roots: -> { [] })
    materializer.sync([gone_channel])

    Then "the link stood after the first pass and is pruned by the second"
    linked
    !link.symlink?

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

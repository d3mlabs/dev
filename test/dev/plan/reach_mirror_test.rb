# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"
require "support/fake_plan_store"
require "support/plan_pull_requests"
require "support/reach_facts"

transform!(RSpock::AST::Transformation)
class Dev::Plan::ReachMirrorTest < Minitest::Test
  include ReachFacts

  REPO = "d3mlabs/demo"
  READ_AT = Time.utc(2026, 12, 29, 15, 0, 0)

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  # A checkout of REPO, so a file of its own issue is `gh-<n>-…` and a
  # file of another repo's issue `gh-<repo>-<n>-…`.
  def build_repo(dir)
    project = File.join(dir, "repo")
    FileUtils.mkdir_p(project)
    system("git", "init", "-q", project, exception: true)
    system("git", "-C", project, "remote", "add", "origin", "git@github.com:#{REPO}.git", exception: true)
    Pathname.new(project)
  end

  # The mirror over a checkout, its merge bases under `dir`, its clock
  # the given instants in turn (the last repeating). Returns [mirror,
  # plans_dir, merge_base].
  def build_mirror(dir, clock: [READ_AT])
    root = build_repo(dir)
    instants = clock.dup
    merge_base = Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state"))
    mirror = Dev::Plan::ReachMirror.new(
      workspace: Dev::Plan::Workspace.new(project_root: root), merge_base: merge_base,
      clock: -> { instants.size > 1 ? instants.shift : instants.fetch(0) },
    )
    [mirror, root / ".cursor" / "plans", merge_base]
  end

  # A plan of this repo whose second node waits on a node of another
  # repo's plan: the reach crosses repos.
  def two_repo_store
    FakePlanStore.new
      .add("#{REPO}#1", title: "Carve system", body: "# Carve system\n\nProse.\n", labels: ["held"], updated_at: "2026-12-20T10:00:00Z")
      .add("#{REPO}#10", title: "Mesh format", parent: "#{REPO}#1", closure: Dev::Plan::Closure::Completed, updated_at: "2026-12-21T10:00:00Z")
      .add("#{REPO}#11", title: "Chunk streaming", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10", "d3mlabs/other#7"], assignees: ["jpduchesne"],
        updated_at: "2026-12-22T10:00:00Z")
      .add("d3mlabs/other#2", title: "Other plan", updated_at: "2026-12-23T10:00:00Z")
      .add("d3mlabs/other#7", title: "Other node", parent: "d3mlabs/other#2", updated_at: "2026-12-24T10:00:00Z")
  end

  def reach_of(store, text = "#{REPO}#1")
    Dev::Plan::GraphReader.new(store: store).reach(ref(text))
  end

  def content(path)
    Dev::Plan::Content.parse(path.read)
  end

  test "refresh writes one pulled plan file per node the walk reached — the plan's, its nodes', the other repo's plan and node — named by each ref's repo, the header the store's facts, the body the issue's" do
    Given "a reach crossing into another repo, the other repo's node carrying a body as GitHub returns one written on Windows"
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, merge_base = build_mirror(dir)
    store = two_repo_store
      .add("d3mlabs/other#7", title: "Other node", parent: "d3mlabs/other#2", body: "# Other node\r\n\r\nWindows prose.\r\n\r\n", updated_at: "2026-12-24T10:00:00Z")
    reach = reach_of(store)

    When
    written = mirror.refresh(reach)

    Then "five files, as pull would name them; each header's store: is the node's facts at the clock's read_at, synced_at the node's updated_at, the body normalized as a pull's, the base recorded"
    written.map { |path| path.basename.to_s } ==
      %w[gh-1-carve-system.plan.md gh-10-mesh-format.plan.md gh-11-chunk-streaming.plan.md gh-other-7-other-node.plan.md gh-other-2-other-plan.plan.md]
    Dir.children(plans_dir).sort == written.map { |path| path.basename.to_s }.sort
    root = content(plans_dir / "gh-1-carve-system.plan.md")
    root.header.synced_at == "2026-12-20T10:00:00Z"
    root.header.store == Dev::Plan::NodeFacts.of(reach.node(ref("1")), sub_issues: [ref("10"), ref("11")], read_at: "2026-12-29T15:00:00Z")
    root.body == "# Carve system\n\nProse.\n"
    root.sub_issues == "\n#{Dev::Plan::SubIssues::MARKER}\n## Sub-issues (1 open, 1 closed)\n\n- [x] #{REPO}#10 Mesh format\n- [ ] #{REPO}#11 Chunk streaming — @jpduchesne — blocked by #{REPO}#10, d3mlabs/other#7\n"
    merge_base.read(REPO, 1, synced_at: "2026-12-20T10:00:00Z") == "# Carve system\n\nProse.\n"
    other = content(plans_dir / "gh-other-7-other-node.plan.md")
    other.header.issue_ref == "d3mlabs/other#7"
    other.header.store.parent == ref("d3mlabs/other#2")
    other.body == "# Other node\n\nWindows prose.\n"
    other.sub_issues.nil?
    merge_base.read("d3mlabs/other", 7, synced_at: "2026-12-24T10:00:00Z") == "# Other node\n\nWindows prose.\n"
    content(plans_dir / "gh-10-mesh-format.plan.md").header.store.closure == Dev::Plan::Closure::Completed

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the directory refreshed from a reach reads back through LocalStore as the graph the reach was read from" do
    Given
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, _merge_base = build_mirror(dir)
    store = two_repo_store
    off_github = reach_of(store)

    When
    mirror.refresh(off_github)
    off_files = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: plans_dir)).reach(ref("1"))

    Then
    reach_facts(off_files) == reach_facts(off_github)
    derived_facts(off_files) == derived_facts(off_github)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a second refresh over a moved store rewrites a clean file whole — header, body and sync point — and read_at advances; the base follows the sync point" do
    Given "the reach written once, then the node built and its body edited on GitHub"
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, merge_base = build_mirror(dir, clock: [READ_AT, READ_AT + 60])
    store = two_repo_store
    mirror.refresh(reach_of(store))
    store.add("#{REPO}#11", title: "Chunk streaming", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], body: "# Chunk streaming\n\nNow with a PR.\n",
      pull_request: PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/40", head: "ai/11-chunk"), updated_at: "2026-12-29T14:00:00Z")
    path = plans_dir / "gh-11-chunk-streaming.plan.md"

    When
    mirror.refresh(reach_of(store))
    after = content(path)

    Then
    after.header.synced_at == "2026-12-29T14:00:00Z"
    after.header.store.read_at == "2026-12-29T15:01:00Z"
    after.header.store.pull_request.url == "https://github.com/#{REPO}/pull/40"
    after.body == "# Chunk streaming\n\nNow with a PR.\n"
    merge_base.read(REPO, 11, synced_at: "2026-12-29T14:00:00Z") == "# Chunk streaming\n\nNow with a PR.\n"
    Dir.children(plans_dir).size == 5

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a file whose body the operator edited keeps its body and its sync point and takes the new header; no base is written for it" do
    Given "the reach written once, the node's file edited by hand, and the store moved on"
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, merge_base = build_mirror(dir, clock: [READ_AT, READ_AT + 60])
    store = two_repo_store
    mirror.refresh(reach_of(store))
    path = plans_dir / "gh-11-chunk-streaming.plan.md"
    edited = content(path)
    edited.with_body(edited.body + "\nAn operator's note.\n").write(path)
    store.add("#{REPO}#11", title: "Chunk streaming", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], body: "# Chunk streaming\n\nGitHub moved too.\n",
      labels: ["failed"], updated_at: "2026-12-29T14:00:00Z")

    When
    mirror.refresh(reach_of(store))
    after = content(path)

    Then
    after.body == "# Chunk streaming\n\nA bug.\n\nAn operator's note.\n"
    after.header.synced_at == "2026-12-22T10:00:00Z"
    after.header.store.read_at == "2026-12-29T15:01:00Z"
    after.header.store.labels == ["failed"]
    after.header.store.blocked_by == [ref("10")]
    merge_base.read(REPO, 11, synced_at: "2026-12-29T14:00:00Z").nil?
    merge_base.read(REPO, 11, synced_at: "2026-12-22T10:00:00Z") == "# Chunk streaming\n\nA bug.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pre-existing file for a node of the reach (#{label}) keeps its frontmatter and session comment; its body #{kept ? "stays" : "becomes the issue's"}, its header is refreshed" do
    Given "a file at the conventional path as `new` or `pull` left it, without a store: block and without a base"
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, _merge_base = build_mirror(dir)
    store = two_repo_store
    path = plans_dir / "gh-10-renamed-by-hand.plan.md"
    header = Dev::Plan::Header.new(owner_repo: REPO, number: 10, synced_at: "2026-12-01T00:00:00Z")
    Dev::Plan::Content.new(
      header: header, session_comment: "<!-- 12345678-1234-1234-1234-123456789abc -->\n", frontmatter: "---\nname: Mesh\n---\n", body: body,
    ).write(path)

    When
    mirror.refresh(reach_of(store))
    after = content(path)

    Then "the file is the one for the node, under its own name; no second file was written for the node"
    Dir.children(plans_dir).none? { |name| name.start_with?("gh-10-mesh") }
    after.session_comment == "<!-- 12345678-1234-1234-1234-123456789abc -->\n"
    after.frontmatter == "---\nname: Mesh\n---\n"
    after.body == (kept ? body : "# Mesh format\n\nA bug.\n")
    after.header.synced_at == (kept ? "2026-12-01T00:00:00Z" : "2026-12-21T10:00:00Z")
    after.header.store.closure == Dev::Plan::Closure::Completed

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                               | body                                  | kept
    "its body the issue's"              | "# Mesh format\n\nA bug.\n"           | false
    "its body the operator's, unsynced" | "# Mesh format\n\nA draft of mine.\n" | true
  end

  test "a sub-plan whose own plan the walk could not read gets no file; its siblings and the rest do" do
    Given "a plan whose sub-plan GitHub refuses to read"
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, _merge_base = build_mirror(dir)
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Plan")
      .add("#{REPO}#5", title: "Sub-plan", parent: "#{REPO}#1")
      .add("#{REPO}#50", title: "Sub node", parent: "#{REPO}#5")
      .add("#{REPO}#6", title: "Leaf", parent: "#{REPO}#1")
    sub_plan = ref("5")
    store.define_singleton_method(:fetch) do |issue_ref|
      raise Dev::Plan::Store::UnreadableError, "#{issue_ref} cannot be read" if issue_ref == sub_plan

      super(issue_ref)
    end
    reach = reach_of(store)

    When
    written = mirror.refresh(reach)

    Then
    reach.unreadable.keys == [ref("5")]
    reach.nodes.key?(ref("5"))
    written.map { |path| path.basename.to_s } == %w[gh-1-plan.plan.md gh-6-leaf.plan.md]
    Dir.children(plans_dir).sort == %w[gh-1-plan.plan.md gh-6-leaf.plan.md]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a node without updated_at is refused as NoSyncPointError, naming the node and the file" do
    Given "a store that carries no updated_at"
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, _merge_base = build_mirror(dir)
    store = FakePlanStore.new.add("#{REPO}#1", title: "Leaf", updated_at: nil)

    When
    error = assert_raises(Dev::Plan::ReachMirror::NoSyncPointError) { mirror.refresh(reach_of(store)) }

    Then
    error.message == "#{REPO}#1 carries no updated_at — nothing to record as #{plans_dir / "gh-1-leaf.plan.md"}'s sync point"
    !plans_dir.exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "two mirrors over one directory each land whole files: after both refresh, every file parses and nothing staged is left" do
    Given "two drivers' mirrors over one checkout"
    dir = Dir.mktmpdir("reach-mirror-test-")
    first, plans_dir, merge_base = build_mirror(dir, clock: [READ_AT])
    second = Dev::Plan::ReachMirror.new(
      workspace: Dev::Plan::Workspace.new(project_root: plans_dir.dirname.dirname), merge_base: merge_base, clock: -> { READ_AT + 5 },
    )
    store = two_repo_store

    When
    first.refresh(reach_of(store))
    second.refresh(reach_of(store, "d3mlabs/other#2"))
    first.refresh(reach_of(store))

    Then
    Dir.children(plans_dir).size == 5
    Dir.children(plans_dir).all? { |name| name.end_with?(".plan.md") }
    plans_dir.glob("*.plan.md").all? { |path| content(path).header.store.is_a?(Dev::Plan::NodeFacts) }
    content(plans_dir / "gh-other-7-other-node.plan.md").header.store.read_at == "2026-12-29T15:00:00Z"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "sweep removes the files a driver left and nobody edited — read_at past the TTL, body clean — and nothing else" do
    Given "a reach written eight days ago; one file edited since, one whose base the guard lost, one whose read_at a hand made no instant, one pulled without a " \
          "store: block, one unlinked draft; and one written just now"
    dir = Dir.mktmpdir("reach-mirror-test-")
    eight_days_ago = READ_AT - (8 * 24 * 60 * 60)
    mirror, plans_dir, merge_base = build_mirror(dir, clock: [eight_days_ago, READ_AT])
    store = two_repo_store
    mirror.refresh(reach_of(store))
    edited = plans_dir / "gh-11-chunk-streaming.plan.md"
    edited.write(edited.read + "\nMine.\n")
    File.delete(merge_base.path_for("d3mlabs/other", 7, synced_at: "2026-12-24T10:00:00Z"))
    no_instant = plans_dir / "gh-10-mesh-format.plan.md"
    no_instant.write(no_instant.read.sub(/read_at: "[^"]+"/, 'read_at: "a week ago"'))
    unpulled = plans_dir / "gh-99-by-new.plan.md"
    Dev::Plan::Content.new(header: Dev::Plan::Header.new(owner_repo: REPO, number: 99, synced_at: "2026-12-01T00:00:00Z"), frontmatter: nil, body: "# New\n").write(unpulled)
    (plans_dir / "draft.plan.md").write("# A draft\n")
    fresh = FakePlanStore.new.add("#{REPO}#3", title: "Fresh leaf")
    mirror.refresh(reach_of(fresh, "#{REPO}#3"))

    When
    removed = mirror.sweep(ttl: Dev::CacheTtl::DEFAULT, now: READ_AT)

    Then "the two untouched files went; the edited one, the one without a base, the one whose read_at is no instant, the unpulled one, the draft and the fresh one stay"
    removed.map { |path| path.basename.to_s }.sort == %w[gh-1-carve-system.plan.md gh-other-2-other-plan.plan.md]
    Dir.children(plans_dir).sort ==
      %w[draft.plan.md gh-10-mesh-format.plan.md gh-11-chunk-streaming.plan.md gh-3-fresh-leaf.plan.md gh-99-by-new.plan.md gh-other-7-other-node.plan.md]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "sweep over a checkout without a plans directory removes nothing" do
    Given
    dir = Dir.mktmpdir("reach-mirror-test-")
    mirror, plans_dir, _merge_base = build_mirror(dir)

    Expect
    mirror.sweep(ttl: Dev::CacheTtl::DEFAULT, now: READ_AT) == []
    !plans_dir.exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

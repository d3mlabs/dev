# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SplitStageTest < Minitest::Test
  REPO = "d3mlabs/demo"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  def body(text)
    Dev::Plan::Body.parse(text, owner_repo: REPO)
  end

  class << self
    # An entry named `slug`, titled after it; a class method so Where rows can build one.
    def entry(slug, title: slug.capitalize, repo: REPO, manual: false, consumes: [], consumed_refs: [], rewrites: nil, rewrites_at: nil)
      Dev::Plan::SplitStage::Entry.new(
        slug: slug, title: title, repo: repo, manual: manual, consumes: consumes, consumed_refs: consumed_refs,
        rewrites: rewrites, rewrites_at: rewrites_at,
      )
    end

    def staged(entries, mappings: [])
      Dev::Plan::SplitStage.new(state: "staged", mappings: mappings, entries: entries)
    end
  end

  def entry(...)
    self.class.entry(...)
  end

  STAGED = <<~MARKDOWN
    ## Subtasks
    <!-- dev-plan:subtasks staged -->
    - old: d3mlabs/demo#12 — The old node — kept as it is
    - base: The base — a title with a dash — repo d3mlabs/demo
    - dependent: The dependent — repo d3mlabs/other — manual — consumes base, plans#104, other#7 — rewrites d3mlabs/demo#11 @ 2026-12-19T10:00:00Z
  MARKDOWN

  test "parse reads a staged section: the mappings, and each entry's title, repo and facts; render writes it back the same" do
    When
    stage = Dev::Plan::SplitStage.parse(body("# Plan\n\nProse.\n\n#{STAGED}\n## Team\n"))

    Then
    stage.staged?
    !stage.applied?
    stage.mappings.map { |mapping| [mapping.slug, mapping.ref.to_s, mapping.title] } == [["old", "d3mlabs/demo#12", "The old node — kept as it is"]]
    base, dependent = stage.entries
    [base.slug, base.title, base.repo, base.manual, base.consumes, base.consumed_refs, base.rewrites] == ["base", "The base — a title with a dash", REPO, false, [], [], nil]
    [dependent.slug, dependent.title, dependent.repo, dependent.manual] == ["dependent", "The dependent", "d3mlabs/other", true]
    dependent.consumes == ["base"]
    dependent.consumed_refs.map(&:to_s) == ["d3mlabs/plans#104", "d3mlabs/other#7"]
    [dependent.rewrites.to_s, dependent.rewrites_at] == ["d3mlabs/demo#11", "2026-12-19T10:00:00Z"]
    stage.map == { "old" => ref("#12"), "dependent" => ref("#11") }
    stage.slugs == ["old", "base", "dependent"]
    stage.render == STAGED
  end

  test "parse reads an applied section as the map and nothing to create, and nil for a body without a marker" do
    Given
    applied = "## Subtasks\n<!-- dev-plan:subtasks applied -->\n- base: d3mlabs/demo#101 — The base\n"

    When
    stage = Dev::Plan::SplitStage.parse(body("# Plan\n\n#{applied}"))

    Then
    stage.applied?
    stage.entries == []
    stage.map == { "base" => ref("#101") }
    stage.render == applied
    Dev::Plan::SplitStage.parse(body("# Plan\n\n## Subtasks\n\n- [x] one\n")).nil?
    Dev::Plan::SplitStage.parse(body("# Plan\n")).nil?
  end

  test "parse refuses #{label} as malformed, naming the line" do
    When
    Dev::Plan::SplitStage.parse(body("# Plan\n\n## Subtasks\n<!-- dev-plan:subtasks #{state} -->\n- #{line}\n"))

    Then
    e = raises Dev::Plan::SplitStage::MalformedError
    e.message.include?(fragment)

    Where
    label                                  | state     | line                                                   | fragment
    "prose under the marker"               | "staged"  | "do the thing"                                         | "\"- do the thing\" is not a node line dev writes"
    "an entry line under applied"          | "applied" | "base: The base — repo d3mlabs/demo"                   | "is not a node line dev writes"
    "a fact dev does not write"            | "staged"  | "base: The base — repo d3mlabs/demo — urgent"          | "carries \"urgent\", not a fact dev writes"
    "a consumed name that is neither"      | "staged"  | "base: The base — repo d3mlabs/demo — consumes Base!"  | "consumes \"Base!\", neither a slug nor a ref"
    "a consumed ref that is malformed"     | "staged"  | "base: The base — repo d3mlabs/demo — consumes demo#x" | "\"demo#x\" is not an issue reference"
    "a rewrites ref that is not qualified" | "staged"  | "base: The base — repo d3mlabs/demo — rewrites #11 @ t" | "names \"#11\", not an owner/repo#n ref"
  end

  test "write_into replaces the section up to the next heading, or appends one to a body without it, one trailing newline either way" do
    Given
    stage = Dev::Plan::SplitStage.new(state: "staged", mappings: [], entries: [entry("base")])
    with_section = "# Plan\n\n## Subtasks\n\n- [ ] one, by hand\n\n## Team\n\nChampion: @jp\n"

    Expect
    stage.write_into(with_section) == "# Plan\n\n#{stage.render}\n## Team\n\nChampion: @jp\n"
    stage.write_into("# Plan\n\nProse.\n\n\n") == "# Plan\n\nProse.\n\n#{stage.render}"
    stage.write_into("# Plan\n\n## Subtasks\n<!-- dev-plan:subtasks applied -->\n- x: d3mlabs/demo#1 — X\n\n\n") == "# Plan\n\n#{stage.render}"
  end

  test "applied maps every entry to the issue it was given, the mappings kept" do
    Given
    stage = Dev::Plan::SplitStage.new(
      state: "staged",
      mappings: [Dev::Plan::SplitStage::Mapping.new(slug: "old", ref: ref("#12"), title: "Old")],
      entries: [entry("base"), entry("dependent", rewrites: ref("#11"), rewrites_at: "t")],
    )

    When
    applied = stage.applied({ "base" => ref("#101"), "dependent" => ref("#11") })

    Then
    applied.applied?
    applied.render == "## Subtasks\n<!-- dev-plan:subtasks applied -->\n- old: d3mlabs/demo#12 — Old\n- base: d3mlabs/demo#101 — Base\n- dependent: d3mlabs/demo#11 — Dependent\n"
  end

  test "order puts every entry after the ones it consumes, ties by slug, a consumed mapping ordering nothing" do
    Given
    stage = Dev::Plan::SplitStage.new(
      state: "staged",
      mappings: [Dev::Plan::SplitStage::Mapping.new(slug: "old", ref: ref("#12"), title: "Old")],
      entries: [entry("c", consumes: ["a", "b"]), entry("b", consumes: ["a", "old"]), entry("a"), entry("z")],
    )

    Expect
    stage.order.map(&:slug) == ["a", "z", "b", "c"]
  end

  test "order refuses #{label} with its own error" do
    When
    stage.order

    Then
    e = raises error
    e.message == message

    Where
    label                               | stage                                                              | error                                         | message
    "a cycle"                           | staged([entry("a", consumes: ["b"]), entry("b", consumes: ["a"])]) | Dev::Plan::SplitStage::CycleError             | "the entries wait on each other in a cycle: a, b"
    "a consumed slug the section lacks" | staged([entry("a", consumes: ["ghost"])])                          | Dev::Plan::SplitStage::UnresolvedSiblingError | "a consumes ghost, not in `## Subtasks`"
  end
end

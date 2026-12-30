# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "dev/cli/builtins/plan_split_command"

# plans#137's retirements (dev#1262), asserted absent: one local shape of
# a plan — the pulled plan file — and one grammar of a split's stage — the
# marked `## Subtasks`. Read off the source and the docs, as issues_test
# reads its invariant: the rule is about the code and the documents, so
# they are read, and a shape that creeps back is a failing build rather
# than a second reader to retire.
transform!(RSpock::AST::Transformation)
class Dev::Plan::RetiredShapesTest < Minitest::Test
  DEV_ROOT = File.expand_path("../../..", __dir__)

  # The verb that carried `--dry`: the one file allowed to spell it, as
  # the retired flag's key.
  SPLIT_COMMAND = "lib/dev/cli/builtins/plan_split_command.rb"

  # The shapes plans#137 retired, each as it was spelled:
  # - the draft's prose fact lines (`Repo:`, `Manual:`, `Node:`, `Kept:`),
  #   which `issue_body` stripped;
  # - the `[owner/repo#?](file)` token a draft named a sibling by;
  # - the July yaml reader — a fenced yaml block read as a staged split —
  #   and the `/split --apply it` check text that named it;
  # - the stage directory under `.cursor/plans/split/`;
  # - `split --dry`, the bare verb's one-release spelling;
  # - `ProposedPlanStore`, the second store the pre-apply check rebuilt a
  #   plan in; `snapshot.json` and `SnapshotStore`, plans#135's shape
  #   this plan amended away before either was written.
  RETIRED = {
    "a draft's fact lines" => /(?:^|["'`\s])(?:Repo|Manual|Node|Kept): (?:owner\/repo|yes|<)/,
    "the sibling token" => /#\?\]\(/,
    "the July yaml reader" => /```yaml\n- |STAGED_SPEC_FENCE|(?:July|older) yaml|yaml spec/,
    "the old check text" => /--apply` it\b/,
    "the stage directory" => %r{\.cursor/plans/split/},
    "split --dry" => %r{split\b[^\n|]{0,30}--dry|/split --dry},
    "ProposedPlanStore" => /ProposedPlanStore/,
    "snapshot.json" => /["'`\/]snapshot\.json|snapshot\.json["'`]/,
    "SnapshotStore" => /SnapshotStore/,
  }.freeze

  test "ProposedPlanStore is gone: no constant, no file" do
    Expect
    !Dev::Plan.const_defined?(:ProposedPlanStore)
    !File.exist?(File.join(DEV_ROOT, "lib/dev/plan/proposed_plan_store.rb"))
  end

  test "Body reads a stage off the marker alone: a `## Subtasks` holding the July yaml, or any unmarked text, is not staged" do
    Given "two sections: the July yaml spec, and prose"
    yaml = Dev::Plan::Body.parse("# T\n\n## Subtasks\n\n```yaml\n- title: A\n  repo: d3mlabs/dev\n```\n", owner_repo: "d3mlabs/plans")
    prose = Dev::Plan::Body.parse("# T\n\n## Subtasks\n\n- [x] one\n", owner_repo: "d3mlabs/plans")

    Expect
    [yaml, prose].map(&:staged_subtasks?) == [false, false]
    [yaml, prose].map(&:subtasks_state) == [nil, nil]
    !Dev::Plan::Body.const_defined?(:STAGED_SPEC_FENCE)
  end

  test "split takes no --dry: not in its flags, not a parameter of the verb, spelled in the command's source as the retired flag's key alone" do
    Given "the leaf and the verb"
    command = Dev::Cli::Builtins::PlanSplitCommand.new(accessor_factory: ->(_ui) { nil })
    source = File.read(File.join(DEV_ROOT, SPLIT_COMMAND))

    Expect
    command.flags.map(&:name) == ["--apply", "--model"]
    command.retired_flags.keys == ["--dry"]
    T::Utils.signature_for_method(Dev::Plan::Accessor.instance_method(:split)).parameters.map(&:last) == %i[ref apply model err]
    source.lines.count { |line| line.include?("--dry") && !line.lstrip.start_with?("#") } == 1
    !Dev::Cli::Builtins::PlanSplitCommand.const_defined?(:DRY_FLAG)
  end

  test "no source under lib/dev/plan spells #{label}" do
    Expect
    plan_sources.select { |_relative, text| text.match?(pattern) }.keys == []

    Where
    label | pattern
    "a draft's fact lines" | RETIRED.fetch("a draft's fact lines")
    "the sibling token" | RETIRED.fetch("the sibling token")
    "the July yaml reader" | RETIRED.fetch("the July yaml reader")
    "the old check text" | RETIRED.fetch("the old check text")
    "the stage directory" | RETIRED.fetch("the stage directory")
    "split --dry" | RETIRED.fetch("split --dry")
    "ProposedPlanStore" | RETIRED.fetch("ProposedPlanStore")
    "snapshot.json" | RETIRED.fetch("snapshot.json")
    "SnapshotStore" | RETIRED.fetch("SnapshotStore")
  end

  test "#{document} describes none of the retired shapes" do
    Given "the document"
    text = File.read(File.join(DEV_ROOT, document))

    Expect "no retired shape is spelled in it; the new shape is"
    RETIRED.select { |_label, pattern| text.match?(pattern) }.keys == []
    text.include?("<!-- dev-plan:subtasks staged -->") || text.include?("`## Subtasks`")
    text.include?("--apply")
    text.include?("store:")

    Where
    document | _
    "docs/agents.md" | nil
    "docs/cli.md" | nil
    "share/cursor-skills/dev-plan/SKILL.md" | nil
  end

  test "the retired patterns read what they are meant to: each matches the spelling it retires" do
    Expect
    RETIRED.fetch("a draft's fact lines").match?("Repo: owner/repo")
    RETIRED.fetch("a draft's fact lines").match?("`Manual: yes`")
    RETIRED.fetch("a draft's fact lines").match?("Node: owner/repo#m @")
    RETIRED.fetch("the sibling token").match?("[owner/repo#?](00-base.plan.md)")
    RETIRED.fetch("the July yaml reader").match?("```yaml\n- title: A")
    RETIRED.fetch("the July yaml reader").match?("or the older yaml spec")
    RETIRED.fetch("the old check text").match?("`/split --apply` it or delete the section")
    RETIRED.fetch("the stage directory").match?(".cursor/plans/split/gh-1/")
    RETIRED.fetch("split --dry").match?("`dev plan split <ref> --dry`")
    RETIRED.fetch("split --dry").match?("/split --dry")
    !RETIRED.fetch("split --dry").match?("`dev plan build <ref> --dry`")
    RETIRED.fetch("snapshot.json").match?("writes `snapshot.json` into")
    !RETIRED.fetch("snapshot.json").match?("out.write(snapshot.json)")
  end

  private

  # @return [Hash{String => String}] each source under lib/dev/plan by its
  #   repo-relative path, comments included — a retired shape named in a
  #   comment is drift as much as one in code
  def plan_sources
    Dir.glob("lib/dev/plan/**/*.rb", base: DEV_ROOT).sort.to_h do |relative|
      [relative, File.read(File.join(DEV_ROOT, relative))]
    end
  end
end

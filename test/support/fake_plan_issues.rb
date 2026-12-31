# typed: false
# frozen_string_literal: true

require "dev/plan/issues"

# An in-memory Dev::Plan::Issues — the one port every issue write goes
# through, the forge behind it not reproducible in a temp dir. Reads are
# answered from what was seeded or created here; every write is recorded
# in order on `writes` as `[verb, *arguments]`, and answers as GitHub
# does (the labels after the write, the comment as posted, the issue as
# updated). `edit_remotely` simulates a GH-side edit (web UI or another
# machine) that bumps updated_at; `refuse_placement!` makes the placement
# writes fail as gh does for an issue the token cannot write, and
# `refuse_assign!` the assignee writes; `stick_assignees!` makes the
# assignee writes change nothing, so the port's readback refuses them.
class FakePlanIssues < Dev::Plan::Issues
  # @return [Array<Array>] every write, in order: `[:add_sub_issue, "owner/repo#n", id]`, …
  attr_reader :writes

  # @param viewer [String] the login `viewer_login` answers
  # @param default_branch [String] what every repo's `default_branch` answers
  # @param permissions [Hash{Array(String, String) => String}] `[owner_repo, login]` to
  #   the permission `collaborator_permission` answers; a pair absent reads `read`
  def initialize(viewer: "operator", default_branch: "main", permissions: {})
    super()
    @viewer = viewer
    @default_branch = default_branch
    @permissions = permissions
    @issues = {}
    @sub_issues = Hash.new { |hash, key| hash[key] = [] }
    @blocked_by = Hash.new { |hash, key| hash[key] = [] }
    @label_sets = Hash.new { |hash, key| hash[key] = [] }
    @assignee_sets = Hash.new { |hash, key| hash[key] = [] }
    @comments = Hash.new { |hash, key| hash[key] = [] }
    @closed = []
    @writes = []
    @refuse_placement = false
    @stick_assignees = false
    @refuse_assign = false
    # Numbers are per repo, as GitHub's are (the same number names a
    # different issue in each repo); ids are global, as GitHub's are.
    @next_number = Hash.new(1)
    @next_id = 1001
    @next_comment_id = 0
    @clock = 0
  end

  # --- the fixture -------------------------------------------------------

  # A GitHub-side edit of the body, bumping updated_at — another machine's
  # push, or the web editor.
  def edit_remotely(owner_repo, number, body:)
    update(owner_repo, number, body: body)
  end

  # Seed a label as though set outside dev (a held plan from another session).
  def seed_label(ref, name)
    @label_sets[ref.to_s] = (labels(ref) + [name]).uniq
  end

  # Seed an assignee as though set outside dev (a plan handed to someone on GitHub).
  def seed_assignee(ref, login)
    @assignee_sets[ref.to_s] = (assignees(ref) + [login]).uniq
  end

  # Make every assignee write change nothing — an assign answers without
  # the login, an unassign with it still on — as GitHub does for a login
  # it cannot assign; the port then raises its readback error.
  def stick_assignees!
    @stick_assignees = true
    self
  end

  # Make every assignee write fail as gh does for an issue the token
  # cannot write.
  def refuse_assign!
    @refuse_assign = true
    self
  end

  # @return [Array<String>] the issue's assignees as the writes left them
  def assignees(ref)
    @assignee_sets[ref.to_s].dup
  end

  # The native sub-issues of a plan, as `dev plan pull` renders them.
  def seed_sub_issue(owner_repo, number, ref:, title:, state: "open", assignees: [], blocked_by: [])
    @sub_issues[[owner_repo, number]] << Dev::Plan::SubIssues::Entry.new(
      ref: ref, title: title, state: state, assignees: assignees, blocked_by: blocked_by,
    )
  end

  # A comment as posted before the test (a previous pass's ⏳), its id
  # growing GitHub-wide.
  #
  # @return [Dev::Plan::Issues::Comment] the comment as seeded
  def seed_comment(ref, body)
    comment = new_comment(ref, body)
    @comments[ref.to_s] << comment
    comment
  end

  # Make every placement write fail, as gh does for an issue the token cannot write.
  def refuse_placement!
    @refuse_placement = true
  end

  # --- what the writes left, for assertions ------------------------------

  # @return [Array<Array(String, Integer)>] [parent ref, child id] per add_sub_issue
  def sub_issue_adds
    @writes.select { |write| write.first == :add_sub_issue }.map { |write| write.drop(1) }
  end

  # @return [Array<Array(String, String)>] [blocked ref, blocker ref] per add_blocked_by
  def blocked_by_adds
    @writes.select { |write| write.first == :add_blocked_by }.map { |write| write.drop(1) }
  end

  # @return [Array<String>] the refs closed as completed, in order
  def closed_completed
    @closed.dup
  end

  # --- the port ----------------------------------------------------------

  def get(owner_repo, number)
    @issues.fetch([owner_repo, number]).dup
  end

  def create(owner_repo, title:, body:)
    number = @next_number[owner_repo]
    @next_number[owner_repo] += 1
    id = @next_id
    @next_id += 1
    @issues[[owner_repo, number]] = Dev::Plan::Issues::Issue.new(
      id: id, number: number, title: title, body: body, updated_at: tick,
      html_url: "https://github.com/#{owner_repo}/issues/#{number}",
    )
    @writes << [:create, "#{owner_repo}##{number}", title]
    get(owner_repo, number)
  end

  def update(owner_repo, number, body:, title: nil)
    issue = @issues.fetch([owner_repo, number])
    issue.body = body
    issue.title = title if title
    issue.updated_at = tick
    @writes << [:update, "#{owner_repo}##{number}", body, title]
    issue.dup
  end

  def sub_issues(owner_repo, number)
    @sub_issues[[owner_repo, number]].dup
  end

  def blocked_by(owner_repo, number)
    @blocked_by["#{owner_repo}##{number}"].dup
  end

  def add_sub_issue(parent, sub_issue_id:)
    refuse("repos/#{parent.owner_repo}/issues/#{parent.number}/sub_issues") if @refuse_placement
    @writes << [:add_sub_issue, parent.to_s, sub_issue_id]
  end

  def reorder_sub_issues(parent, refs)
    @writes << [:reorder_sub_issues, parent.to_s, refs.map(&:to_s)]
  end

  # Assignees as GitHub holds them: a write answers the logins read back,
  # and one the readback does not show is the port's typed refusal.
  def assign(ref, login)
    refuse("repos/#{ref.owner_repo}/issues/#{ref.number}/assignees") if @refuse_assign
    @writes << [:assign, ref.to_s, login]
    @assignee_sets[ref.to_s] = (assignees(ref) + [login]).uniq unless @stick_assignees
    after = assignees(ref)
    raise Dev::Plan::Issues::AssigneeUnchangedError, "#{login} could not be assigned to #{ref}: not among its assignees after the write" unless after.include?(login)

    after
  end

  def unassign(ref, login)
    refuse("repos/#{ref.owner_repo}/issues/#{ref.number}/assignees") if @refuse_assign
    @writes << [:unassign, ref.to_s, login]
    @assignee_sets[ref.to_s] = assignees(ref) - [login] unless @stick_assignees
    after = assignees(ref)
    raise Dev::Plan::Issues::AssigneeUnchangedError, "#{login} could not be unassigned from #{ref}: still among its assignees after the write" if after.include?(login)

    after
  end

  def add_blocked_by(issue, blocker)
    refuse("repos/#{issue.owner_repo}/issues/#{issue.number}/dependencies/blocked_by") if @refuse_placement
    @writes << [:add_blocked_by, issue.to_s, blocker.to_s]
    @blocked_by[issue.to_s] << blocker.to_s
  end

  def comment(ref, body)
    posted = new_comment(ref, body)
    @comments[ref.to_s] << posted
    @writes << [:comment, ref.to_s, body]
    posted
  end

  def comments(ref)
    @comments[ref.to_s].dup
  end

  def edit_comment(ref, id, body)
    index = @comments[ref.to_s].index { |existing| existing.id == id }
    raise Dev::Plan::Issues::Error, "gh api repos/#{ref.owner_repo}/issues/comments/#{id} failed: HTTP 404: Not Found" if index.nil?

    @comments[ref.to_s][index] = Dev::Plan::Issues::Comment.new(id: id, url: @comments[ref.to_s][index].url, body: body)
    @writes << [:edit_comment, ref.to_s, id, body]
  end

  def close_completed(ref)
    @closed << ref.to_s
    @writes << [:close_completed, ref.to_s]
  end

  # Labels as GitHub holds them: a write answers the names read back.
  def labels(ref)
    @label_sets[ref.to_s].dup
  end

  def add_labels(ref, names)
    refuse("repos/#{ref.owner_repo}/issues/#{ref.number}/labels") if @refuse_placement
    @writes << [:add_labels, ref.to_s, names]
    @label_sets[ref.to_s] = (labels(ref) + names).uniq
  end

  def remove_label(ref, name)
    @writes << [:remove_label, ref.to_s, name]
    @label_sets[ref.to_s] = labels(ref) - [name]
  end

  def collaborator_permission(owner_repo, login)
    @permissions.fetch([owner_repo, login], "read")
  end

  def viewer_login
    @viewer
  end

  def default_branch(_owner_repo)
    @default_branch
  end

  private

  def new_comment(ref, body)
    @next_comment_id += 1
    Dev::Plan::Issues::Comment.new(
      id: @next_comment_id, url: "https://github.com/#{ref.owner_repo}/issues/#{ref.number}#issuecomment-#{@next_comment_id}", body: body,
    )
  end

  def refuse(path)
    raise Dev::Plan::Issues::Error, "gh api #{path} failed: HTTP 403"
  end

  def tick
    @clock += 1
    format("2026-07-13T00:00:%02dZ", @clock)
  end
end

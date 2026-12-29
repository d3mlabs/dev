# typed: false
# frozen_string_literal: true

require "digest"
require "fileutils"
require "pathname"
require "dev/lifecycle/git"
require "dev/plan/node_checkout"
require "dev/plan/node_worktree"
require "dev/plan/workflows_patch"

# The `Dev::Plan::NodeCheckout` role over a plain directory (dev#1271):
# what a test of a node's pass or of `apply-workflows` stands where the
# node repo's checkout would be, no git behind it. A worktree is a
# directory under `<root>/.git/dev/worktrees/<n>`, seeded with the files
# the test declares per branch; origin is a list of branch names the
# test edits mid-pass when a base merges while the agent works. Every
# call the pass makes is recorded — `prepared`, `removed`, `fetched`, and
# on the worktree `commits`, `pushes`, `applied` — so a test asserts on
# the record instead of reading git. The fake knows no ignore rules:
# everything written under a worktree's path counts as the agent's.
class FakeNodeCheckout < Dev::Plan::NodeCheckout
  # What `prepare` was asked for, once.
  Prepared = Struct.new(:number, :branch, :bases, :default_branch, keyword_init: true)

  # @return [Array<String>] the branches origin has now; `push` adds to it, a test removes from it
  attr_reader :origin_branches
  # @return [Array<Prepared>] what every worktree was stood for, in order
  attr_reader :prepared
  # @return [Array<FakeNodeWorktree>] every worktree stood, in order — what it committed and pushed is on it
  attr_reader :worktrees
  # @return [Array<String>] the branch of every worktree removed, in order
  attr_reader :removed
  # @return [Array<String>] every branch fetched, in order
  attr_reader :fetched

  # @param root [Pathname] where the checkout stands; its worktrees go under `<root>/.git/dev/worktrees/<n>`
  # @param origin_branches [Array<String>] the branches origin has
  # @param files [Hash{String => Hash{String => String}}] the files a branch carries, by branch; a
  #   worktree stood on bases holds the default branch's files and each stacked base's
  # @param refuse_remove [String, nil] what git says when it refuses to remove a worktree; nil removes
  # @param reject_patch [String, nil] what git says when `apply` rejects a patch; nil applies
  # @param refuse_push [String, nil] what the remote says when it refuses a push; nil pushes
  def initialize(root:, origin_branches: ["main"], files: {}, refuse_remove: nil, reject_patch: nil, refuse_push: nil)
    super(git: Dev::Lifecycle::Git.new(root: root))
    @origin_branches = origin_branches.dup
    @files = files
    @refuse_remove = refuse_remove
    @reject_patch = reject_patch
    @refuse_push = refuse_push
    @prepared = []
    @worktrees = []
    @removed = []
    @fetched = []
  end

  # @return [Pathname] `<root>/.git`, whether or not it exists
  def common_dir
    root / ".git"
  end

  # The worktree as the real one stands it: a tree a previous pass left
  # is replaced; the bases still on origin are stacked, the first fetched
  # as the start, the rest merged; a base gone from origin is stood on
  # through the default branch.
  #
  # @return [FakeNodeWorktree]
  def prepare(number:, branch:, bases:, default_branch:)
    path = worktree_path(number)
    FileUtils.rm_rf(path)
    present, gone = bases.partition { |base| remote_has?(base) }
    fetch(present.first || default_branch)
    present.drop(1).each { |base| fetch(base) }
    seeded = seed(path, [default_branch, *present])
    @prepared << Prepared.new(number: number, branch: branch, bases: bases, default_branch: default_branch)
    base_branch = present.last || default_branch
    base = Dev::Plan::NodeWorktree::Base.new(branch: base_branch, sha: sha_of(base_branch), stacked: present, gone: gone, default_branch: default_branch)
    worktree = FakeNodeWorktree.new(
      git: Dev::Lifecycle::Git.new(root: path), branch: branch, base: base,
      checkout: self, seeded: seeded, reject_patch: @reject_patch, refuse_push: @refuse_push,
    )
    @worktrees << worktree
    worktree
  end

  # @raise [Dev::Lifecycle::Git::CommandFailedError] when the test declared removals refused
  def remove(worktree)
    if @refuse_remove
      raise Dev::Lifecycle::Git::CommandFailedError, "git worktree remove --force #{worktree.path} failed in #{root}: #{@refuse_remove}"
    end

    FileUtils.rm_rf(worktree.path)
    @removed << worktree.branch
  end

  def origin_url
    "https://github.com/fake/origin.git"
  end

  # @param branch [String]
  # @return [Boolean] whether origin has the branch now
  def remote_has?(branch)
    @origin_branches.include?(branch)
  end

  # @param branch [String]
  # @return [void]
  def fetch(branch)
    @fetched << branch
  end

  # The fixed sha a branch stands at: what a stamp records as the base.
  #
  # @param branch [String]
  # @return [String]
  def sha_of(branch)
    Digest::SHA1.hexdigest(branch)
  end

  # A branch pushed is on origin from then on.
  #
  # @param branch [String]
  # @return [void]
  def pushed(branch)
    @origin_branches << branch unless remote_has?(branch)
  end

  private

  # @param path [Pathname] the worktree
  # @param branches [Array<String>] whose files it holds, later ones over earlier
  # @return [Hash{String => String}] the tree written, by relative path
  def seed(path, branches)
    path.mkpath
    tree = branches.each_with_object({}) { |branch, files| files.merge!(@files.fetch(branch, {})) }
    tree.each do |relative, content|
      file = path / relative
      file.dirname.mkpath
      file.write(content)
    end
    tree
  end
end unless defined?(FakeNodeCheckout)

# The `Dev::Plan::NodeWorktree` role over the directory `FakeNodeCheckout`
# seeded: the index is the difference between the tree now and what was
# seeded (later, what the last commit left), a commit records it and
# answers a fake sha, a push records and lands the branch on origin.
class FakeNodeWorktree < Dev::Plan::NodeWorktree
  # One commit as recorded: the files it carried are the index's paths, sorted.
  Commit = Struct.new(:sha, :message, :allow_empty, :identity, :files, keyword_init: true)

  # @return [Array<Commit>] every commit, in order
  attr_reader :commits
  # @return [Array<String>] the remote branch of every push, in order: the node's for `push`, the target's for `push_onto`
  attr_reader :pushes
  # @return [Array<String>] every patch applied, in order
  attr_reader :applied

  # @param checkout [FakeNodeCheckout] whose origin answers `on_origin?`
  # @param seeded [Hash{String => String}] the tree as stood, by relative path
  # @param reject_patch [String, nil] what git says when `apply` rejects a patch; nil applies
  # @param refuse_push [String, nil] what the remote says when it refuses a push; nil pushes
  def initialize(git:, branch:, base:, checkout:, seeded:, reject_patch: nil, refuse_push: nil)
    super(git: git, branch: branch, base: base)
    @checkout = checkout
    @committed = seeded
    @reject_patch = reject_patch
    @refuse_push = refuse_push
    @index = {}
    @commits = []
    @pushes = []
    @applied = []
  end

  def ensure_clean!
    changes = changes_since_commit
    return if changes.empty?

    raise DirtyTreeError, "#{path} has uncommitted changes — a pass starts from a clean tree:\n#{changes.keys.join("\n")}"
  end

  # Every change since the last commit enters the index, a nested checkout's tree apart.
  #
  # @return [Boolean] whether anything is staged
  def stage_changes
    @index = changes_since_commit
    !@index.empty?
  end

  # The staged changes under `.github/workflows` leave the index as a
  # patch, one `diff --git` section per file; the tree keeps the files.
  #
  # @return [String, nil] nil when nothing staged touches a workflow
  def withhold_workflows
    withheld, kept = @index.partition { |relative, _content| relative.start_with?("#{WORKFLOWS_DIR}/") }
    return nil if withheld.empty?

    @index = kept.to_h
    withheld.map { |relative, content| diff_of(relative, content) }.join
  end

  # The files a patch names enter the index, holding the patch.
  #
  # @raise [Dev::Lifecycle::Git::CommandFailedError] when the test declared patches rejected
  def apply(patch)
    raise Dev::Lifecycle::Git::CommandFailedError, "git apply --index - failed in #{path}: #{@reject_patch}" if @reject_patch

    @applied << patch
    patch.scan(Dev::Plan::WorkflowsPatch::FILE_HEADER).flatten.each { |relative| @index[relative] = patch }
  end

  # @raise [Dev::Lifecycle::Git::CommandFailedError] an empty index not allowed, as git refuses it
  def commit(message, allow_empty: false, identity: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
    if @index.empty? && !allow_empty
      raise Dev::Lifecycle::Git::CommandFailedError, "git commit -q -m #{message} failed in #{path}: nothing to commit, working tree clean"
    end

    sha = Digest::SHA1.hexdigest("#{branch}@#{@commits.size + 1}")
    @commits << Commit.new(sha: sha, message: message, allow_empty: allow_empty, identity: identity, files: @index.keys.sort)
    @committed = @committed.merge(@index).compact
    @index = {}
    sha
  end

  # @raise [Dev::Lifecycle::Git::CommandFailedError] when the test declared pushes refused
  def push
    refuse_push!("push --force-with-lease #{REMOTE} #{branch}")
    @pushes << branch
    @checkout.pushed(branch)
  end

  # @raise [Dev::Lifecycle::Git::CommandFailedError] when the test declared pushes refused
  def push_onto(remote_branch)
    refuse_push!("push #{REMOTE} #{branch}:refs/heads/#{remote_branch}")
    @pushes << remote_branch
  end

  # @param name [String] a branch
  # @return [Boolean] whether origin has it now
  def on_origin?(name)
    @checkout.remote_has?(name)
  end

  # @return [Array<String>] the directories under the path holding a `.git` entry, relative, sorted
  def added_gitlinks
    path.glob("**/.git", File::FNM_DOTMATCH).map { |gitlink| gitlink.dirname.relative_path_from(path).to_s }.sort - ["."]
  end

  private

  # @param argv [String] the push as git would spell it
  # @return [void]
  # @raise [Dev::Lifecycle::Git::CommandFailedError]
  def refuse_push!(argv)
    raise Dev::Lifecycle::Git::CommandFailedError, "git #{argv} failed in #{path}: #{@refuse_push}" if @refuse_push
  end

  # @return [Hash{String => String, nil}] what differs from the last commit, by relative path; nil for a deletion
  def changes_since_commit
    now = snapshot
    (now.keys | @committed.keys).sort.each_with_object({}) do |relative, changes|
      changes[relative] = now[relative] if now[relative] != @committed[relative]
    end
  end

  # @return [Hash{String => String}] the files under the path, a nested checkout's apart, by relative path
  def snapshot
    gitlinks = added_gitlinks
    path.glob("**/*", File::FNM_DOTMATCH).select(&:file?).each_with_object({}) do |file, tree|
      relative = file.relative_path_from(path).to_s
      next if gitlinks.any? { |gitlink| relative.start_with?("#{gitlink}/") }

      tree[relative] = file.read
    end
  end

  # One file's section of a unified diff: against the last commit's content, or as a new or deleted file.
  #
  # @param relative [String]
  # @param content [String, nil] the file now; nil once deleted
  # @return [String]
  def diff_of(relative, content)
    before = @committed[relative]
    header = ["diff --git a/#{relative} b/#{relative}\n"]
    header << "new file mode 100644\n" if before.nil?
    header << "deleted file mode 100644\n" if content.nil?
    header << "--- #{before.nil? ? "/dev/null" : "a/#{relative}"}\n"
    header << "+++ #{content.nil? ? "/dev/null" : "b/#{relative}"}\n"
    removed = (before || "").lines.map { |line| "-#{line}" }
    added = (content || "").lines.map { |line| "+#{line}" }
    (header + removed + added).join
  end
end unless defined?(FakeNodeWorktree)

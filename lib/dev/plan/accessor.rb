# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "stringio"
require_relative "../agent/accessor"
require_relative "../cache_ttl"
require_relative "../elapsed_time"
require_relative "../footprint"
require_relative "../host_probe_guard"
require_relative "../lifecycle/gh"
require_relative "../lifecycle/git"
require_relative "../lifecycle/workflow_runs"
require_relative "../platform"
require_relative "../ui"
require_relative "actions_executor"
require_relative "board_acts"
require_relative "board_presenter"
require_relative "board_session"
require_relative "build_event"
require_relative "build_record"
require_relative "build_records"
require_relative "build_stamp"
require_relative "checkouts"
require_relative "child_dev"
require_relative "drift"
require_relative "driver_identity"
require_relative "driver_job"
require_relative "driver_process"
require_relative "driver_watcher"
require_relative "executor"
require_relative "fork_point_marker"
require_relative "github_pull_requests"
require_relative "github_runs"
require_relative "in_process_executor"
require_relative "jobs_cap"
require_relative "lock_dir"
require_relative "node_checkout"
require_relative "node_job"
require_relative "issue_locks"
require_relative "node_pass"
require_relative "node_draft"
require_relative "node_facts"
require_relative "node_worktree"
require_relative "orchestrator"
require_relative "project_policy"
require_relative "provenance"
require_relative "pull_request"
require_relative "reach_mirror"
require_relative "read_meter"
require_relative "repository_lock"
require_relative "requester"
require_relative "resumable_mark"
require_relative "rework_ledger"
require_relative "rework_rule"
require_relative "screen"
require_relative "split_prompt"
require_relative "split_proposal"
require_relative "split_rehearsal"
require_relative "split_stage"
require_relative "terminal_board_view"
require_relative "topology"
require_relative "workflows_patch"

module Dev
  module Plan
    # Dispatch for `dev plan …` — the local half of ai-flow. The GitHub issue
    # is the canonical plan; the local `.plan.md` is a transient working copy.
    # Every mutation goes through the conflict guard: a push refuses when the
    # remote body changed since the recorded merge base, so the local copy can
    # never clobber newer remote edits.
    #
    # Every verb speaks through the Ui: a frame per verb, a spin
    # per captured gh call, a note per outcome — the one-line result
    # (`pushed … to …`) last, so a run log reads as it always did. Preflight
    # refusals (a usage error, an unlinked file) raise before the frame opens.
    class Accessor
      extend T::Sig

      # RuntimeError so Dev::Cli::Runner's clean-error rescue prints the usage
      # instead of a backtrace (same for the other plan error classes).
      class UsageError < RuntimeError; end

      # The issue was created (or fetched) and the plan file linked, but a
      # placement write — under its parent, or an edge to a blocker — was
      # refused. The message names the issue so the write can be redone.
      class PlacementError < RuntimeError; end

      # `graph --check` found a failure: the verdict a script reads as the
      # non-zero exit, the findings already rendered or in the snapshot.
      class ChecksFailedError < RuntimeError; end

      # A mark written or lifted — `held`, `failed` — did not read back as
      # such: the label is still (or still not) on the issue after the
      # write; or the store refused the write, the message its words.
      class HoldError < RuntimeError; end

      # `build` from a ref another identity drives (plans#139, *driving
      # is claiming*): its driving assignee, or its nearest ancestor's,
      # is another login — a developer's laptop, the build user's relays
      # — and this driver would only converge on their runs. The message
      # names the login.
      class DrivenByAnotherError < RuntimeError; end

      # The push edits a section a node links while that node's pass is
      # dispatched or running: the pass read the previous text and would
      # open its PR against it. `--force` pushes anyway; a `held` plan is
      # exempt, its nodes being paused by hand.
      class AffectedNodeInFlightError < RuntimeError; end

      # A laptop driver found a driver of the plan running on GitHub: the
      # plan is being built there, and a second driver would only
      # converge on its runs. The message carries the run's link.
      class DriverRunningError < RuntimeError; end

      # The split's agent pass answered with something `SplitProposal` cannot
      # read, twice: once as asked, once told what was wrong.
      class ProposalRefusedError < RuntimeError; end

      # The proposal needs another plan to say something different, and
      # the plan's `### Amends` does not carry that edit as done.
      class AmendsPendingError < RuntimeError; end

      # A proposed node reads as editing a plan body — a spec edit is an
      # `### Amends` entry, never a node.
      class PlanEditNodeError < RuntimeError; end

      # A manual node is proposed and the plan's `## Team` names no
      # champion to assign it to.
      class NoChampionError < RuntimeError; end

      # A draft rewrites a node that changed since the stage was written:
      # the split's conflict guard, as `push`'s merge base is.
      class StaleStageError < RuntimeError; end

      # `watch` named a ref no local driver on this machine has built, or
      # a dispatch id with no record.
      class NoBuildError < RuntimeError; end

      # `watch <ref>` or `open <ref>` draws a board, and there is no
      # terminal to draw on.
      class NoTerminalError < RuntimeError; end

      # The local driver `build --local` started ended without success —
      # a check failure, a refusal, a crash — its log naming why.
      class DriverFailedError < RuntimeError; end

      # `stop` named a build whose driver is not running: finished, or
      # gone without a tally.
      class DriverNotRunningError < RuntimeError; end

      # The driver was stopped before its first pass: nothing ran, and
      # there is no tally to write.
      class BuildStoppedError < RuntimeError; end

      # `apply-workflows` named a PR that merged: its head is gone from
      # under the patch, and a wrong tree is the next PR's, never a push
      # onto a merged one (dev#1181).
      class PullRequestMergedError < RuntimeError; end

      # `apply-workflows` found no workflow patch in the PR's comments or
      # its node's — none was withheld, or it was applied already.
      class NoWorkflowsPatchError < RuntimeError; end

      # `apply-workflows` named a PR whose repo this machine has no
      # checkout of: there is no tree to apply the patch in.
      class NoCheckoutError < RuntimeError; end

      # The patch does not apply on the PR's head; the message names the
      # worktree kept with git's account, for a hand to finish.
      class PatchRejectedError < RuntimeError; end

      # The push of the applied patch was refused — the head moved
      # meanwhile, or the credentials may not; the worktree is kept and
      # named.
      class PushRefusedError < RuntimeError; end

      # The `workflows-patch` label is still on the PR after the removal.
      class LabelError < RuntimeError; end

      # What `apply-workflows` commits the patch as — the operator's
      # commit, by their git identity.
      APPLY_WORKFLOWS_MESSAGE = "Apply the pass's workflow changes"
      # The local branch the throwaway worktree holds: never the PR's own
      # name, which the operator's clone may hold too.
      APPLY_WORKFLOWS_BRANCH = "dev-plan/apply-workflows/%<number>d"

      # Builds the executor a `build` runs its nodes through: the
      # dispatched one, speaking on `err` where the verb's own lines go,
      # or under `--local` the in-process one capped at `jobs` (nil: no
      # cap, every ready node), its passes' logs under the driver's build
      # record (nil off `--local`).
      ExecutorFactory = T.type_alias do
        T.proc.params(local: T::Boolean, jobs: T.nilable(Integer), err: T.any(IO, StringIO), ui: Dev::Ui, record: T.nilable(BuildRecord))
          .returns(Executor)
      end

      # Answers the terminal a board may draw on, or nil where there is
      # none (a pipe, a file, a job). Asked once per verb that may draw.
      ScreenFactory = T.type_alias { T.proc.returns(T.nilable(Screen)) }

      # The verb the project's `agent: models:` is read for on a split's pass.
      SPLIT_VERB = "split"

      # The runner label a `--local` build's dispatches carry: no runner, this machine.
      LOCAL_RUNNER = "local"

      # How `watch`'s listing prints a time: local, to the minute.
      LISTING_TIME_FORMAT = "%Y-%m-%d %H:%M"
      # How often a watcher, a board or a stop looks at a driver's record, in seconds.
      POLL_INTERVAL = DriverWatcher::POLL_INTERVAL
      # Holding still for seconds: between looks, and through a driver's tick.
      Sleeper = T.type_alias { T.proc.params(seconds: Numeric).void }
      # The process's own sleep; a test hands its own.
      DEFAULT_SLEEPER = T.let(->(seconds) { Kernel.sleep(seconds) }, Sleeper)
      # How long a finished or abandoned build record is kept after its
      # last write before a starting driver removes it (dev#1196): the
      # one TTL across dev, what `dev cache gc` keeps an unused tree for.
      RECORD_TTL = Dev::CacheTtl::DEFAULT
      # What the listing says of a record the next driver start removes.
      NEXT_BUILD_REMOVES = "next build removes it"
      # How `watch`'s listing counts a build's passes (dev#1179): an ended
      # one by its outcome, one still to end by its status.
      RUN_OUTCOME_WORDS = T.let(
        {
          Run::Outcome::Success => "succeeded", Run::Outcome::Failure => "failed", Run::Outcome::Busy => "busy", Run::Outcome::Neutral => "neutral",
        }.freeze,
        T::Hash[Run::Outcome, String],
      )
      RUN_STATUS_WORDS = T.let(
        { Run::Status::Queued => "queued", Run::Status::InProgress => "running" }.freeze,
        T::Hash[Run::Status, String],
      )

      # Where an issue sits among the plans: the plan it is a sub-issue of and
      # the issues it waits on, read from what was typed. Both empty is the
      # unplaced default, so every verb takes one.
      class Placement
        extend T::Sig

        # @return [Dev::Plan::IssueRef, nil]
        sig { returns(T.nilable(IssueRef)) }
        attr_reader :parent

        # @return [Array<Dev::Plan::IssueRef>]
        sig { returns(T::Array[IssueRef]) }
        attr_reader :blocked_by

        sig { params(parent: T.nilable(IssueRef), blocked_by: T::Array[IssueRef]).void }
        def initialize(parent:, blocked_by:)
          @parent = parent
          @blocked_by = blocked_by
        end

        class << self
          extend T::Sig

          # @param parent [String, nil] as typed
          # @param blocked_by [Array<String>] as typed
          # @param default_repo [String] "owner/repo" a bare number belongs to
          # @param default_org [String, nil] the owner `repo#n` expands under
          # @return [Placement]
          # @raise [Dev::Plan::Accessor::UsageError] on a malformed ref
          sig do
            params(parent: T.nilable(String), blocked_by: T::Array[String], default_repo: String, default_org: T.nilable(String))
              .returns(Placement)
          end
          def parse(parent, blocked_by, default_repo:, default_org: nil)
            new(
              parent: parent && IssueRef.parse(parent, default_repo:, default_org:),
              blocked_by: blocked_by.map { |text| IssueRef.parse(text, default_repo:, default_org:) },
            )
          rescue IssueRef::MalformedError => e
            raise UsageError, e.message
          end
        end
      end

      # One public method per verb; the `plan` group in the command tree
      # routes each to its leaf, which calls #refresh_host and then the verb
      # with the values it parsed from argv.

      # @param project_root [Pathname] the workspace root (from dev's context)
      # @param ui [Dev::Ui] the terminal the verbs speak through
      # @param workspace [Dev::Plan::Workspace, nil]
      # @param issues [Dev::Plan::Issues, nil] the port every issue write goes
      #   through; the GitHub adapter by default
      # @param settings [Dev::Settings, nil]
      # @param merge_base [Dev::Plan::MergeBase, nil]
      # @param host_service [Dev::HostService, nil] the machine-convergence
      #   hook point (shipped skill links + org learnings artifacts)
      # @param store [Dev::Plan::Store, nil] where `graph` reads plans; GitHub by default
      # @param command_line [Dev::Plan::CommandLine] CLI boundary (injectable for tests)
      # @param pull_requests [Dev::Plan::GithubPullRequests, nil]
      # @param agent [Dev::Agent::Accessor, nil] the launcher `build-node` runs its pass through
      # @param node_pass [Dev::Plan::NodePass, nil] the pass itself; built from the
      #   parts above by default (the checkout is the project root)
      # @param executor_factory [Proc, nil] builds the `Plan::Executor` a `build`
      #   runs its nodes through: by default the dispatched one over the plan
      #   workflow, or under `--local` the in-process one over this machine's
      #   checkouts under the jobs cap in effect, its passes echoed through the build's Ui
      # @param runs [Dev::Plan::GithubRuns, nil] where `push` and the dispatched
      #   executor read the runs of nodes; GitHub's listing of the plan workflow by default
      # @param workflow_runs [Dev::Lifecycle::WorkflowRuns, nil] the forge's side of
      #   a dispatch, what the dispatched executor dispatches and locates with
      # @param build_records [Dev::Plan::BuildRecords, nil] this machine's local
      #   drivers' records, under the state home by default — resolved on first
      #   use, through the host-probe guard, since the state home is this machine's
      # @param node_locks [Dev::Plan::IssueLocks, nil] the per-node locks local
      #   drivers converge on, under the state home by default — resolved on
      #   first use, through the guard, as the records are
      # @param tick_locks [Dev::Plan::IssueLocks, nil] the per-plan locks a
      #   local driver holds for each pass (plans#139), under the state home
      #   beside the node locks by default — resolved on first use, through
      #   the guard, as the node locks are
      # @param repository_locks [Dev::Plan::LockDir, nil] the per-checkout locks a
      #   pass holds for each write to a shared `.git` (dev#1368), under the
      #   state home beside the node and tick locks by default — resolved on
      #   first use, through the guard, as they are
      # @param checkouts [Dev::Plan::Checkouts, nil] where this machine's checkouts
      #   of other repos are — under `$DEV_CD_ROOT` by default, resolved on first
      #   use through the host-probe guard, since the search root is this machine's
      # @param screen_factory [Proc, nil] answers the terminal a board draws
      #   on, nil without one; by default the process's own stdin and stdout
      #   when both are terminals — asked on first use, through the guard
      # @param dev [Array<String>] the dev command a `build --local` starts
      #   its driver as; this dev's own `bin/dev` by default
      # @param clock [Proc] the instant now — what `pull` records as the
      #   header's `read_at`; the wall clock by default, a test's own otherwise
      # @param poll_interval [Float] seconds between a watcher's, a board's or a
      #   stop's looks at a driver's record
      # @param sleeper [Proc] how a look's wait and a driver's tick hold still;
      #   the process's sleep by default, a test's own otherwise
      # @param drivers [Class] what starts a driver as a process of its own and
      #   stops one by pid: `DriverProcess`, or a test's stand-in
      sig do
        params(
          project_root: Pathname,
          ui: Dev::Ui,
          command_line: CommandLine,
          workspace: T.nilable(Workspace),
          issues: T.nilable(Issues),
          settings: T.untyped,
          merge_base: T.nilable(MergeBase),
          host_service: T.nilable(Dev::HostService),
          store: T.nilable(Store),
          pull_requests: T.untyped,
          agent: T.nilable(Dev::Agent::Accessor),
          node_pass: T.nilable(NodePass),
          executor_factory: T.nilable(ExecutorFactory),
          runs: T.untyped,
          workflow_runs: T.nilable(Dev::Lifecycle::WorkflowRuns),
          build_records: T.nilable(BuildRecords),
          node_locks: T.nilable(IssueLocks),
          tick_locks: T.nilable(IssueLocks),
          repository_locks: T.nilable(LockDir),
          checkouts: T.nilable(Checkouts),
          screen_factory: T.nilable(ScreenFactory),
          dev: T::Array[String],
          clock: Orchestrator::Clock,
          poll_interval: Float,
          sleeper: Sleeper,
          drivers: BoardPresenter::Drivers,
        ).void
      end
      def initialize(project_root:, ui:, command_line: CommandLine.new, workspace: nil, issues: nil,
                     settings: nil, merge_base: nil, host_service: nil, store: nil, pull_requests: nil, agent: nil,
                     node_pass: nil, executor_factory: nil, runs: nil, workflow_runs: nil, build_records: nil, node_locks: nil,
                     tick_locks: nil, repository_locks: nil, checkouts: nil, screen_factory: nil, dev: ChildDev::OWN_DEV,
                     clock: Orchestrator::DEFAULT_CLOCK, poll_interval: POLL_INTERVAL, sleeper: DEFAULT_SLEEPER, drivers: DriverProcess)
        @project_root = project_root
        @ui = ui
        @build_records = build_records
        @node_locks = node_locks
        @tick_locks = tick_locks
        @repository_locks = repository_locks
        @checkouts = checkouts
        @dev = dev
        @clock = clock
        @poll_interval = poll_interval
        @sleeper = sleeper
        @drivers = drivers
        @screen_factory = T.let(
          screen_factory || lambda do
            HostProbeGuard.probe("the terminal (Screen.attached)", inject: "screen_factory:") do
              # The process's own streams, not the Ui's: cli-ui wraps `$stdout`
              # to draw frame bars, and a board must not be drawn through them.
              Screen.attached(input: STDIN, output: STDOUT, host_os: Platform.os)
            end
          end,
          ScreenFactory,
        )
        @command_line = command_line
        @workspace = T.let(workspace || Workspace.new(project_root: project_root, executor: command_line), Workspace)
        # The one place the GitHub adapter is named: every verb writes
        # through the port, so a test stands a fake behind it (plans#137).
        @issues = T.let(issues || GithubIssues.new(executor: command_line), Issues)
        @settings = T.let(settings || Dev::Settings.new, T.untyped)
        @merge_base = T.let(merge_base || MergeBase.new, MergeBase)
        # The reach as pulled plan files (plans#137): what a local driver writes before its first pass and after every pass.
        @reach_mirror = T.let(ReachMirror.new(workspace: @workspace, merge_base: @merge_base, clock: clock), ReachMirror)
        @host_service = T.let(host_service || Dev::HostService.new(settings: @settings), Dev::HostService)
        # The one meter the store records every query's cost on and the
        # driver reads per pass (plans#136); an injected store writes nothing into it.
        @meter = T.let(ReadMeter.new, ReadMeter)
        @store = T.let(store || GitHubStore.new(executor: command_line, meter: @meter), Store)
        # The one implementation of hold, resume, pause, drive and rework (plans#135): the verbs and the board's keys act through it.
        @board_acts = T.let(BoardActs.new(issues: @issues, store: @store), BoardActs)
        @graph_reader = T.let(GraphReader.new(store: @store), GraphReader)
        @split_rehearsal = T.let(SplitRehearsal.new(graph_reader: @graph_reader, store: @store, clock: clock), SplitRehearsal)
        @graph_renderer = T.let(GraphRenderer.new, GraphRenderer)
        @pull_requests = T.let(pull_requests || GithubPullRequests.new(executor: command_line), T.untyped)
        @agent = agent
        @node_pass = node_pass
        @runs = T.let(runs || GithubRuns.new(executor: command_line), T.untyped)
        @workflow_runs = T.let(
          workflow_runs || Dev::Lifecycle::WorkflowRuns.new(gh: Dev::Lifecycle::Gh.new(root: project_root)),
          Dev::Lifecycle::WorkflowRuns,
        )
        @executor_factory = T.let(
          executor_factory || ->(local, jobs, err, ui, record) { local && record ? in_process_executor(jobs, ui, record) : actions_executor(err) },
          ExecutorFactory,
        )
        # The token's login, once read: a driver reads it once at start (plans#139) and caches it nowhere but here.
        @viewer_login = T.let(nil, T.nilable(String))
      end

      # The hook point every `dev plan` verb runs first: refresh the skill
      # links (dev's own, the project's gem set) and the org learnings
      # artifacts. Cheap and idempotent
      # (content-compared, the network pull bounded by a short timeout), so
      # every invocation can afford it.
      #
      # @return [void]
      sig { void }
      def refresh_host
        @host_service.sync_skills(project_root: @project_root)
        @host_service.sync_learnings(project_root: @project_root)
      end

      # `dev plan new "<title>" [--blank] [--org | --repo <owner/repo>]` —
      # create the issue first (it is canonical from birth), then
      # materialize the linked local working copy. The issue lands in this
      # checkout's repo, the org plans repo under `org`, or the repo `repo`
      # names — a node of a plan whose work lands elsewhere, filed without
      # leaving the checkout (dev#1183). The body is templated by default
      # (dev's bundled tech-design template) so every project plan is born
      # at brief stage with the Tech design skeleton; `blank` scaffolds
      # just the H1 for lightweight/freeform
      # plans. Org plans are scaffolded with a `Target repos:` line: they
      # usually span repos, and the line narrows /split's routing menu (see
      # ai-flow's docs/plan-lifecycle.md). Left blank it is inert — the menu
      # falls back to every org repo.
      #
      # An issue filed while a plan is being built is placed as it is born:
      # `parent` makes it a native sub-issue of that plan and each `blocked_by`
      # an edge to what it waits on — the two facts GitHub holds that `gh` has
      # no verb for (milestone, labels and the rest have `gh issue edit`).
      # Refs are read against the target repo (`IssueRef.parse`); a malformed
      # one is refused before anything is created. A templated body is
      # prefilled from the placement: Background with the parent's anchors,
      # Out with the parent's other children, Consumes with one placeholder
      # per blocker (`Prefill`).
      #
      # @param title [String] the issue title (and the plan's H1)
      # @param blank [Boolean] scaffold only the H1
      # @param org [Boolean] target the org plans repo
      # @param repo [String, nil] the repo to create in, as typed: `owner/repo`, or a bare `repo` under `default_org`
      # @param parent [String, nil] the plan to place it under, as typed
      # @param blocked_by [Array<String>] the issues it waits on, as typed
      # @return [void]
      # @raise [UsageError] on a malformed ref or repo, or `org` beside `repo`
      # @raise [PlacementError] when a placement write is refused after the issue exists
      sig do
        params(
          title: String, blank: T::Boolean, org: T::Boolean, repo: T.nilable(String), parent: T.nilable(String),
          blocked_by: T::Array[String],
        ).void
      end
      def new_plan(title, blank:, org:, repo: nil, parent: nil, blocked_by: [])
        owner_repo = target_repo(org:, repo:)
        placement = Placement.parse(parent, blocked_by, default_repo: owner_repo, default_org: @settings.default_org)
        @ui.frame("Creating \"#{title}\" at #{owner_repo}") do
          body = "# #{title}\n"
          body += "\nTarget repos:\n<!-- comma-separated owner/repo list — declares scope; /split routes sub-issues within it -->\n" if org
          body += "\n#{prefilled_template(placement:)}" unless blank
          issue = @ui.spin("Creating the issue at #{owner_repo}") do
            @issues.create(owner_repo, title: title, body: Dev::Plan.to_issue_body(body))
          end
          path = write_linked_plan(owner_repo, issue, body)
          placed = place(owner_repo, issue, placement)
          @ui.note("{{v}} created #{owner_repo}##{issue.number} (#{issue.html_url})#{placed}")
          @ui.note("plan file: #{path}")
        end
      end

      # The template body for a new plan: dev's bundle, the one the
      # installed dev ships, whichever repo the plan targets. Templating
      # never reads a repo or the network.
      #
      # @return [String] the markdown template body
      sig { returns(String) }
      def template_body
        Templates.bundle_body
      end

      # The template with the sections the placement already answers filled
      # (`Prefill`). The parent is read once, for its title, page and
      # children; blockers need no read — their refs are the placeholders.
      # An unplaced plan gets the template as it is.
      #
      # @param placement [Placement]
      # @return [String] the markdown template body, prefilled
      sig { params(placement: Placement).returns(String) }
      def prefilled_template(placement:)
        template = template_body
        parent_ref = placement.parent
        return template if parent_ref.nil? && placement.blocked_by.empty?

        parent, siblings =
          if parent_ref
            @ui.spin("Fetching #{parent_ref} and its sub-issues") do
              issue = @issues.get(parent_ref.owner_repo, parent_ref.number)
              [
                Prefill::Parent.new(ref: parent_ref, title: issue.title, html_url: issue.html_url),
                @issues.sub_issues(parent_ref.owner_repo, parent_ref.number),
              ]
            end
          else
            [nil, []]
          end
        Prefill.apply(template, parent: parent, siblings: siblings, blockers: placement.blocked_by)
      end

      # `dev plan init` — materialize the plan workflow stub at
      # `.github/workflows/dev-plan.yml`, the job a `dev plan build` driver
      # dispatches this repo's nodes as (working tree only; review with
      # `git diff` and commit — human merge stays the gate). Only a
      # marker-carrying copy is ever overwritten: a repo that edited the
      # file and dropped its marker owns it.
      #
      # @return [void]
      sig { void }
      def init
        DispatchWorkflow.new(root: @project_root).mirror.converge(
          ui: @ui, title: "Plan workflow stub", created: "commit it so `dev plan build` can dispatch this repo's nodes.",
        )
      end

      # `dev plan link <ref> [<file>] [--org]` attaches a plan file to an
      # existing issue in any repo (local content stays; `push` publishes
      # it), while `dev plan link <file> [--org | --repo <owner/repo>]`
      # creates the issue from the file, where `new` would. A target in one
      # of `IssueRef`'s forms is the issue; anything else is the file. The
      # ref names its repo, so `repo` beside one is refused as a second way
      # to say it; a bare `--parent`/`--blocked-by` ref is read in the repo
      # the issue lives in.
      #
      # @param target [String] an issue ref, or the plan file to create from
      # @param file [String, nil] the plan file to attach to issue `target`
      # @param org [Boolean] a bare number is the org plans repo's; the file creates there
      # @param repo [String, nil] the repo to create the issue in, as typed (see #new_plan)
      # @param parent [String, nil] the plan to place the issue under, as typed (see #new_plan)
      # @param blocked_by [Array<String>] the issues it waits on, as typed
      # @return [void]
      # @raise [UsageError] on a malformed ref or repo, `org` beside `repo`, or `repo` beside a ref
      # @raise [PlacementError] when a placement write is refused
      sig do
        params(
          target: String, file: T.nilable(String), org: T::Boolean, repo: T.nilable(String), parent: T.nilable(String),
          blocked_by: T::Array[String],
        ).void
      end
      def link(target, file:, org:, repo: nil, parent: nil, blocked_by: [])
        if IssueRef.ref?(target)
          raise UsageError, "`dev plan link <ref>` takes no --repo — the ref names its repo (#{IssueRef::FORMS})" if repo

          ref = parse_ref(target, org:)
          placement = Placement.parse(parent, blocked_by, default_repo: ref.owner_repo, default_org: @settings.default_org)
          link_to_existing(ref, file, placement:)
        else
          owner_repo = target_repo(org:, repo:)
          placement = Placement.parse(parent, blocked_by, default_repo: owner_repo, default_org: @settings.default_org)
          create_from_file(target, owner_repo, placement:)
        end
      end

      sig { params(ref: IssueRef, file: T.nilable(String), placement: Placement).void }
      def link_to_existing(ref, file, placement:)
        path = file ? Pathname.new(file) : sole_unlinked_plan
        plan = Content.parse(path.read)
        raise UsageError, "#{path} is already linked to #{T.must(plan.header).issue_ref}" if plan.header

        owner_repo = ref.owner_repo
        @ui.frame("Linking #{path} to #{ref}") do
          issue = @ui.spin("Fetching #{ref}") { @issues.get(owner_repo, ref.number) }
          # Record the remote as the sync point but keep the local content: the
          # file is a draft ahead of the issue until `dev plan push` publishes it.
          new_header = Header.new(owner_repo: owner_repo, number: issue.number, synced_at: issue.updated_at)
          target = move_into_convention(path, owner_repo, issue)
          plan.with_header(new_header).write(target)
          @merge_base.write(owner_repo, issue.number, Dev::Plan.from_issue_body(issue.body), synced_at: issue.updated_at)
          placed = place(owner_repo, issue, placement)
          @ui.note("{{v}} linked #{target} to #{ref} (#{issue.html_url})#{placed}")
          @ui.note("local content kept — run `dev plan push` to publish it.")
        end
      end

      sig { params(file: String, owner_repo: String, placement: Placement).void }
      def create_from_file(file, owner_repo, placement:)
        path = Pathname.new(file)
        raise UsageError, "no such plan file: #{path}" unless path.exist?

        plan = Content.parse(path.read)
        raise UsageError, "#{path} is already linked to #{T.must(plan.header).issue_ref}" if plan.header

        @ui.frame("Creating an issue from #{path} at #{owner_repo}") do
          title = extract_title(plan.body) || path.basename(".plan.md").to_s
          issue = @ui.spin("Creating the issue at #{owner_repo}") do
            @issues.create(owner_repo, title: title, body: Dev::Plan.to_issue_body(plan.body))
          end
          target = move_into_convention(path, owner_repo, issue)
          write_linked_plan(
            owner_repo, issue, plan.body,
            path: target, frontmatter: plan.frontmatter, session_comment: plan.session_comment
          )
          placed = place(owner_repo, issue, placement)
          @ui.note("{{v}} created #{owner_repo}##{issue.number} from #{path} (#{issue.html_url})#{placed}")
          @ui.note("plan file: #{target}")
        end
      end

      # `dev plan pull <ref> [--merge] [--org]` — fetch the issue into the
      # local plan. The ref is any `IssueRef` form, so a node of another
      # target repo is pulled from this checkout (`pull ai-flow#268` from
      # dev's); the file is named by the ref's repo (`Workspace#plan_path`),
      # so the same number in two repos never collides. A clean local copy
      # is overwritten; a diverged one needs `merge` (3-way against the
      # recorded base) so local work is never discarded.
      #
      # Beside the body, the pull reads the issue through the store and
      # writes what it read into the header's `store:` block (plans#137):
      # the facts `LocalStore` reads the file by. The block is the
      # store's and is written whole on every pull, whatever the body's
      # state — a hand edit to it never survives the next pull.
      #
      # @param ref [String] the issue as typed; a bare number is this repo's, or the org plans repo's under `org`
      # @param merge [Boolean] 3-way merge a diverged local copy
      # @param org [Boolean] a bare number is the org plans repo's
      # @return [void]
      # @raise [UsageError] a malformed ref
      sig { params(ref: String, merge: T::Boolean, org: T::Boolean).void }
      def pull(ref, merge:, org:)
        issue_ref = parse_ref(ref, org:)
        owner_repo = issue_ref.owner_repo
        @ui.frame("Pulling #{issue_ref}") do
          issue, sub_issues, facts = @ui.spin("Fetching #{issue_ref}") do
            read = @store.fetch(issue_ref)
            [
              @issues.get(owner_repo, issue_ref.number),
              SubIssues.render(@issues.sub_issues(owner_repo, issue_ref.number)),
              NodeFacts.of(read.root, sub_issues: read.nodes.map(&:ref), read_at: @clock.call.utc.iso8601),
            ]
          end
          remote_body = Dev::Plan.from_issue_body(issue.body)
          path = find_linked_plan(issue_ref) || @workspace.plan_path(owner_repo, issue_ref.number, issue.title)

          if path.exist?
            pull_into(path, issue, issue_ref, remote_body, sub_issues, facts, merge:)
          else
            write_linked_plan(owner_repo, issue, remote_body, path: path, sub_issues: sub_issues, facts: facts)
            @ui.note("{{v}} pulled #{issue_ref} into #{path}")
          end
        end
      end

      # The pull against an existing local copy: overwrite a clean one, leave
      # the body of one that is ahead, merge a diverged one when asked,
      # refuse otherwise. The sub-issues render and the header's `store:`
      # block are refreshed whenever the file is written — they are
      # GitHub's state, never the local side's.
      #
      # @param path [Pathname] the linked plan on disk
      # @param issue [Dev::Plan::Issues::Issue]
      # @param ref [IssueRef] the issue pulled
      # @param remote_body [String] the issue's markdown body
      # @param sub_issues [String, nil] the sub-issues render, as fetched
      # @param facts [NodeFacts] what the store read of the issue
      # @param merge [Boolean] 3-way merge a diverged local copy
      # @return [void]
      sig do
        params(
          path: Pathname,
          issue: Issues::Issue,
          ref: IssueRef,
          remote_body: String,
          sub_issues: T.nilable(String),
          facts: NodeFacts,
          merge: T::Boolean,
        ).void
      end
      def pull_into(path, issue, ref, remote_body, sub_issues, facts, merge:)
        plan = Content.parse(path.read)
        header = plan.header
        base = header.nil? ? nil : @merge_base.read(ref.owner_repo, ref.number, synced_at: header.synced_at)
        return pull_without_record(path, issue, ref, plan, remote_body, sub_issues, facts, merge:) if base.nil?

        local_dirty = plan.body != base
        remote_dirty = remote_body != base

        if !local_dirty
          write_linked_plan(
            ref.owner_repo, issue, remote_body,
            path: path, frontmatter: plan.frontmatter, session_comment: plan.session_comment, sub_issues: sub_issues, facts: facts
          )
          @ui.note(remote_dirty ? "{{v}} pulled #{ref} into #{path}" : "{{v}} #{path} is already up to date.")
        elsif !remote_dirty
          # The body is the guard's and stays; the header takes the facts
          # under the sync point it had, since the issue's body did not move.
          plan.with_header(T.must(header).with_store(facts)).with_sub_issues(sub_issues).write(path)
          @ui.note("local plan is ahead of #{ref} — nothing to pull. Run `dev plan push`.")
        elsif merge
          merge_pull(path, issue, ref, plan.with_sub_issues(sub_issues), base, remote_body, facts)
        else
          raise "both #{path} and #{ref} changed since the last sync — " \
                "run `dev plan pull #{ref} --merge`."
        end
      end

      # The pull when nothing records what this file was last synced to
      # (the state dir cleared, the file copied from another machine, a
      # header hand-edited): the local body is either the issue's, and the
      # sync is recorded, or it differs and nothing is overwritten —
      # `--merge` keeps it over the issue's as a copy ahead of the issue,
      # and without `--merge` the pull refuses, naming both ways out.
      #
      # @param path [Pathname] the linked plan on disk
      # @param issue [Dev::Plan::Issues::Issue]
      # @param ref [IssueRef] the issue pulled
      # @param plan [Content] the local file as parsed
      # @param remote_body [String] the issue's markdown body
      # @param sub_issues [String, nil] the sub-issues render, as fetched
      # @param facts [NodeFacts] what the store read of the issue
      # @param merge [Boolean] keep the local body over the issue's
      # @return [void]
      sig do
        params(
          path: Pathname,
          issue: Issues::Issue,
          ref: IssueRef,
          plan: Content,
          remote_body: String,
          sub_issues: T.nilable(String),
          facts: NodeFacts,
          merge: T::Boolean,
        ).void
      end
      def pull_without_record(path, issue, ref, plan, remote_body, sub_issues, facts, merge:)
        if plan.body == remote_body
          write_linked_plan(
            ref.owner_repo, issue, remote_body,
            path: path, frontmatter: plan.frontmatter, session_comment: plan.session_comment, sub_issues: sub_issues, facts: facts
          )
          @ui.note("{{v}} #{path} is already up to date.")
        elsif merge
          merge_pull(path, issue, ref, plan.with_sub_issues(sub_issues), remote_body, remote_body, facts)
        else
          raise "no record of #{path}'s last sync, and its body differs from #{ref} — " \
                "`dev plan pull #{ref} --merge` keeps the local body over the issue's (then `dev plan push` publishes it), " \
                "or delete the file to take the issue's body."
        end
      end

      sig do
        params(
          path: Pathname,
          issue: Issues::Issue,
          ref: IssueRef,
          plan: Content,
          base: String,
          remote_body: String,
          facts: NodeFacts,
        ).void
      end
      def merge_pull(path, issue, ref, plan, base, remote_body, facts)
        result = @ui.spin("Merging #{ref} into #{path}") do
          Merge.three_way(local: plan.body, base: base, remote: remote_body, executor: @command_line)
        end
        # The remote becomes the new base either way: the merged local copy is
        # now "ahead" of the issue, and `push` publishes it. Frontmatter is
        # carried through from the local side untouched; the sub-issues
        # render and the facts the caller set are the fresh ones.
        header = Header.new(owner_repo: ref.owner_repo, number: ref.number, synced_at: issue.updated_at, store: facts)
        plan.with_header(header).with_body(result.content).write(path)
        @merge_base.write(ref.owner_repo, ref.number, remote_body, synced_at: issue.updated_at)
        if result.conflicts?
          @ui.note("{{x}} merged with conflicts — resolve the markers in #{path}, then run `dev plan push`.")
        else
          @ui.note("{{v}} merged #{ref} into #{path} — run `dev plan push` to publish.")
        end
      end

      # `dev plan push [<file>|<ref>] [--org]` — PATCH the issue body iff the
      # remote hasn't changed since the recorded base; otherwise fail with
      # instructions. A ref, in any `IssueRef` form, resolves through the
      # same workspace lookup `pull` uses (`--org` makes a bare number the
      # org plans repo's, symmetric with pull); a file path never needs
      # either — the target repo comes from the file's header, so plans of
      # any repo push transparently.
      #
      # A plan with nodes is pushed through the drift report (dev#1079): the
      # sections whose anchors nodes link, compared against the body on
      # GitHub — the one the nodes were written against — name the nodes
      # the edit reaches, and the push refuses while one of them is
      # dispatched or running, since its pass read the previous text.
      # `--force` pushes anyway and the report says so; a `held` plan is
      # exempt, its nodes being paused by hand.
      #
      # @param target [String, nil] a plan file or an issue ref as typed; nil
      #   for the workspace's sole linked plan
      # @param org [Boolean] a bare number is the org plans repo's
      # @param force [Boolean] push under an affected node's pass
      # @return [void]
      # @raise [UsageError] a malformed ref, or a ref with no linked plan here
      # @raise [AffectedNodeInFlightError] without `--force`, when the edit
      #   reaches a node whose pass is dispatched or running
      sig { params(target: T.nilable(String), org: T::Boolean, force: T::Boolean).void }
      def push(target, org:, force: false)
        push_file(push_path(target, org:), force:)
      end

      # The push of one linked plan file: the guard, the drift report, the
      # update, the edges its Consumes ride, and — unless `check` is off —
      # the check report. `split` pushes its section through here with
      # the report off: a staged plan fails the check by design, and the
      # apply judges what stands afterwards itself.
      #
      # @param path [Pathname] the linked plan file
      # @param force [Boolean] push under an affected node's pass
      # @param check [Boolean] report the check after the update
      # @return [void]
      # @raise [UsageError] a file with no header
      # @raise [AffectedNodeInFlightError]
      sig { params(path: Pathname, force: T::Boolean, check: T::Boolean).void }
      def push_file(path, force:, check: true)
        plan = Content.parse(path.read)
        raise UsageError, "#{path} has no ai-flow header — link it first with `dev plan link`." unless plan.header
        raise "#{path} contains unresolved merge conflict markers — resolve them before pushing." if plan.body.include?("<<<<<<<")

        header = T.must(plan.header)
        @ui.frame("Pushing #{path} to #{header.issue_ref}") do
          issue = @ui.spin("Fetching #{header.issue_ref}") { @issues.get(header.owner_repo, header.number) }
          remote_body = Dev::Plan.from_issue_body(issue.body)
          base = @merge_base.read(header.owner_repo, header.number, synced_at: header.synced_at)

          # Guard: refuse when the remote body diverged from the base recorded at
          # last sync. Comparing bodies (not updated_at) keeps comments/labels —
          # which also bump updated_at — from blocking a legitimate push.
          remote_changed = base ? remote_body != base : issue.updated_at != header.synced_at
          if remote_changed
            raise "#{header.issue_ref} changed since the last sync — " \
                  "run `dev plan pull #{header.issue_ref} --merge`, then push again."
          end

          if Dev::Plan.from_issue_body(Dev::Plan.to_issue_body(plan.body)) == remote_body
            record_sync(path, plan, issue)
            @ui.note("{{v}} #{header.issue_ref} is already in sync.")
          else
            report_drift(header, before: remote_body, after: plan.body, force:)
            updated = @ui.spin("Updating #{header.issue_ref}") { update_issue(header, plan, issue) }
            record_sync(path, plan, updated)
            ref = IssueRef.new(owner_repo: header.owner_repo, number: header.number)
            placed = place_consumed_edges(ref, updated, plan.body)
            @ui.note("{{v}} pushed #{path} to #{header.issue_ref} (#{updated.html_url})#{placed}")
            report_checks(ref) if check
          end
        end
      end

      # A Consumes entry rides a `blocked_by` edge; the edges the pushed
      # body's well-formed entries name and the issue lacks are written
      # here, so the check that follows judges the body, not the author's
      # memory of `gh api`. An entry with no leading name is the check's
      # failure, its ref not an edge yet; an edge no Consumes rides is
      # left, the check names it.
      #
      # @param ref [IssueRef] the pushed issue
      # @param issue [Issues::Issue] as updated
      # @param body [String] the pushed body
      # @return [String] what the result line says of the edges
      # @raise [PlacementError] when an edge write is refused
      sig { params(ref: IssueRef, issue: Issues::Issue, body: String).returns(String) }
      def place_consumed_edges(ref, issue, body)
        named = Body.parse(body, owner_repo: ref.owner_repo).consumes.reject { |consumption| consumption.name.nil? }.flat_map(&:refs).uniq
        return "" if named.empty?

        had = @ui.spin("Reading #{ref}'s edges") { @store.fetch(ref).root.blocked_by }
        place(ref.owner_repo, issue, Placement.new(parent: nil, blocked_by: named - had))
      end

      # `graph --check` over the pushed ref's reach, read off GitHub after
      # the update so it judges what every node will read, each failure a
      # note in the check's words and a count to close; never a refusal —
      # a half-written body is pushed to be rendered, and its red is the
      # author's to fix at the edit that made it red.
      #
      # @param ref [IssueRef] the pushed issue
      # @return [void]
      sig { params(ref: IssueRef).void }
      def report_checks(ref)
        checks = @ui.spin("Checking #{ref}") { Checks.new(reach: @graph_reader.reach(ref)).call }
        failures = checks.select(&:failure?)
        return if failures.empty?

        failures.each { |check| @ui.note(BuildEvent::CheckFinding.new(check: check, plan: ref.to_s).row(from: ref.owner_repo).text) }
        @ui.note("{{!}} #{ref}: #{failures.size} check failure#{"s" unless failures.size == 1} — the plan does not build until fixed")
      end

      # `dev plan hook-after-edit` — the Cursor afterFileEdit hook entry point.
      # Reads the hook's JSON payload from stdin and no-ops unless the edited
      # file is a linked plan in this workspace; a linked plan auto-pushes
      # through the same guarded sync (a guard refusal raises, surfacing in
      # Cursor's Hooks channel — exactly when the user must pull --merge).
      #
      # @param input [IO, StringIO] the hook's JSON payload
      # @return [void]
      sig { params(input: T.any(IO, StringIO)).void }
      def hook_after_edit(input)
        payload = JSON.parse(T.must(input.read))
        edited = payload["file_path"] || payload["filePath"]
        return if edited.nil? || edited.empty?

        path = Pathname.new(edited)
        return unless path.to_s.end_with?(".plan.md") && path.exist?
        return unless path.expand_path.to_s.start_with?(@workspace.plans_dir.expand_path.to_s)

        plan = Content.parse(path.read)
        return unless plan.header

        push(path.to_s, org: false)
      end

      # `dev plan status` — sync state of every linked plan in the workspace:
      # clean / ahead (local edits) / behind (remote edits) / diverged (both).
      # One frame for the plans dir: its footprint fact first, then a spin
      # per issue fetched and one line per plan.
      #
      # @return [void]
      sig { void }
      def status
        @ui.frame("Linked plans (#{@workspace.plans_dir})") do
          Dev::Footprint.warn_missing(@ui, @project_root, [Workspace::GITIGNORE_FOOTPRINT])
          files = @workspace.linked_plan_files
          if files.empty?
            @ui.note("no linked plans in #{@workspace.plans_dir}.")
          else
            files.map { |path| status_line(path) }.each { |line| @ui.note(line) }
          end
        end
      end

      # `dev plan graph <ref> [--reach] [--deep] [--check] [--json]` /
      # `dev plan graph --org […]` — the plan's DAG read off GitHub on every
      # call, states derived and never stored. `<ref>` is any issue; the
      # graph shown is its *subtree* — what a bare `build` drives — with
      # its external blockers shown as waiting, and `reach` widens it to
      # the subtree plus, transitively, every node its nodes are blocked
      # by, in whatever plan, each node outside the subtree labelled with
      # its plan — what `build --reach` drives. Either way every plan the
      # graph touches is read whole, so a state never depends on the
      # selection. `deep` flattens sub-plans; `org` roots the graph at
      # every open plan of the org plans repo.
      #
      # The terminal render is the Ui's; `json` is a plumbing form — the
      # snapshot alone on `out`, nothing else said on stdout. `check`
      # applies plans#104's validity rules: notices are reported, and any
      # failure ends the verb non-zero.
      #
      # @param ref [String, nil] the issue as typed; nil with `org`
      # @param reach [Boolean] show the reach, not the subtree alone
      # @param json [Boolean] print the snapshot as JSON
      # @param check [Boolean] apply the validity rules, failing on any failure
      # @param deep [Boolean] show every sub-plan's nodes
      # @param org [Boolean] root at every open plan of the org plans repo
      # @param out [IO, StringIO] where the JSON snapshot goes
      # @return [void]
      # @raise [UsageError] a malformed ref, or a ref with `org`
      # @raise [ChecksFailedError] when `check` found a failure
      sig do
        params(
          ref: T.nilable(String),
          reach: T::Boolean,
          json: T::Boolean,
          check: T::Boolean,
          deep: T::Boolean,
          org: T::Boolean,
          out: T.any(IO, StringIO),
        ).void
      end
      def graph(ref, reach: false, json: false, check: false, deep: false, org: false, out: $stdout)
        issue = graph_subject(ref, org:)
        snapshot = if json
          graph_snapshot(issue, reach:, check:, deep:, abandoned: ->(_ref, _record) {})
        else
          @ui.frame(graph_title(issue, reach:)) do
            # Said after the spin, so the notice lands as a line of the frame, not inside the spinner.
            abandoned = T.let([], T::Array[String])
            snap = @ui.spin(graph_reading(issue)) do
              graph_snapshot(issue, reach:, check:, deep:, abandoned: ->(node, record) { abandoned << record.abandoned_notice(node, from: issue&.owner_repo) })
            end
            abandoned.each { |notice| @ui.note(notice) }
            @graph_renderer.lines(snap, width: @ui.width).each { |line| @ui.note(line) }
            snap
          end
        end
        out.write(snapshot.json) if json
        return unless snapshot.failed?

        failures = snapshot.checks.count(&:failure?)
        raise ChecksFailedError,
          "#{snapshot.reach.scope}: #{failures} check failure#{"s" unless failures == 1} — the plan does not build until fixed"
      end

      # `dev plan split <ref> [--apply] [--model <id>]` — decompose a plan
      # into the nodes that build it (plans#104, *a node is a plan*;
      # plans#137, *the stage is the plan's `## Subtasks`*). The bare verb
      # stages: the plan is pulled, the agent proposes the decomposition
      # over its body and its existing nodes (`SplitPrompt`,
      # `SplitProposal`), and the proposal is written into the plan's
      # `## Subtasks` under a `staged` marker — one line per node with its
      # slug, title, repo and facts (`SplitStage`) — and pushed, each new
      # node rendered as an unlinked draft plan file beside the pulled
      # plan with a header of `slug:` and `plan:` (`NodeDraft`): a
      # templated body — goal, Success criteria, Background into the
      # plan, In, Out, Provides, Consumes. The staged plan is judged by
      # `graph --check` before anything is written (`SplitRehearsal`).
      # A plan whose every staged entry has a draft is re-staged from the
      # files, no proposal asked — edit a draft, run the verb again, and
      # the section says what the files say.
      #
      # `--apply` creates the staged nodes from the section and its
      # drafts: the plan is held first when its root lacks `held` (unless
      # `plan.split_hold` is `false`), so the nodes wait for review until
      # `build <ref>` lifts it; then each by `link`'s machinery under the
      # plan with the `blocked_by` edges its Consumes name, blockers
      # first; a `manual` entry gets the `manual` label and the plan's
      # champion as assignee; each draft is linked to its issue; the
      # section is rewritten `applied` — the map of slugs to issues — and
      # the native sub-issue list put in topological order, so it reads
      # as `graph` does. Nothing is written into a child's body to carry
      # identity.
      #
      # A re-run reconciles by slug against the map: a proposed node whose
      # slug the map holds is kept as it stands when the node is closed,
      # has a PR, or links only anchors the plan still has — gaining, if
      # open without a PR, the Consumes entries and edges the proposal
      # adds, its prose untouched; an open node resting on an anchor the
      # plan lost is rewritten from the proposal (the line says `rewrites
      # <ref> @ <updated_at>`, and the apply refuses when the node moved
      # since); a new slug is a new node, a retitled one the same node; a
      # node the proposal leaves out stays in the map, reported and never
      # closed.
      #
      # A node never edits a plan body: a proposal that names an `amends`
      # entry is refused until the plan's `### Amends` carries it with its
      # *(done <date>)* mark, and a node that reads as a plan edit is
      # refused outright.
      #
      # @param ref [String] the plan, as typed
      # @param apply [Boolean] create the staged nodes; else propose and stage
      # @param model [String, nil] `--model` for the proposal pass
      # @param err [IO, StringIO] where the agent's pass streams
      # @return [void]
      # @raise [UsageError] a malformed ref, a plan with no body to split, an apply with nothing staged or a draft missing
      # @raise [ProposalRefusedError] the agent's output is not a proposal, after one repair round
      # @raise [AmendsPendingError] the proposal needs a plan edit the author has not made
      # @raise [PlanEditNodeError] a proposed node reads as editing a plan body
      # @raise [NoChampionError] a manual node is proposed and the plan names no champion
      # @raise [ChecksFailedError] the staged plan fails `graph --check`
      # @raise [HoldError] the hold the apply puts on the plan did not read back
      # @raise [Dev::Settings::InvalidSettingError] a `plan.split_hold` that is neither `true` nor `false`
      # @raise [StaleStageError] a node an entry rewrites changed since the stage was written
      # @raise [PlacementError] a placement write was refused after a node was created
      sig { params(ref: String, apply: T::Boolean, model: T.nilable(String), err: T.any(IO, StringIO)).void }
      def split(ref, apply: false, model: nil, err: $stderr)
        plan_ref = parse_ref(ref)
        @ui.frame("Splitting #{plan_ref}#{" (apply)" if apply}") do
          apply ? apply_split(plan_ref) : stage_split(plan_ref, model:, err:)
        end
      end

      # `dev plan build-node <plan> <node> [--model <id>] [--local]
      # [--rework]` — one node's agent pass in a worktree of this
      # checkout's repo (NodePass, dev#1143): the brief from the node's
      # body, its blockers' Provides and PR diffs, the parent's TL;DR and
      # Key decisions, its siblings' titles and the base refs; the result
      # a PR on `ai/<n>-…` with the requester's humans as reviewers
      # (dev#1298: a machine user is never asked), or the node
      # closed as completed under the agent's `Complete:` reason
      # (dev#1244), the worktree removed; a pass that leaves neither
      # fails, and a failed pass keeps the worktree and names it in its
      # mark. Inside the plan workflow's job the dispatch inputs are read
      # from the environment the stub set (`DEV_PLAN_*`) — the identity the
      # driver drove as among them, recorded in the mark beside the
      # requester the driver derived (plans#139); `local` runs the same
      # pass for the operator,
      # who is then the requester and drives as this machine's identity
      # (`plan.driver`, else the token's login), with the bases read off
      # the blockers' open PRs and the node as typed on the start
      # comment's driver line. `rework` is the pass on the node's
      # existing branch instead (dev#1333): the worktree on the PR's head,
      # rebased onto the PR's base — the agent resolving what the rebase
      # stops on — then the fix loop, then a push to the same branch, on
      # this machine or under a job as the App (dev#1339), where the
      # workflow changes the branch carried are withheld again as the
      # pass's patch; refused for a branch whose head a person committed.
      #
      # @param plan [String] the plan, as typed
      # @param node [String] the node, as typed; the plan itself for a leaf
      # @param model [String, nil] `--model`, over the node's own
      # @param local [Boolean] run outside a job
      # @param rework [Boolean] rework the node's existing PR
      # @param environment [Hash{String => String, nil}] the process environment
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [NodeJob::IncompleteDispatchError] outside a job without `local`
      # @raise [DriverIdentity::NotAssignableError] under `local`, no identity this machine can drive as
      # @raise [NodePass::ManualNodeError, NodePass::NotReadyError, NodePass::NotANodeError] a preflight refusal
      # @raise [NodePass::NoPullRequestError, NodePass::BranchTakenError, NodeCheckout::BranchGoneError] a rework's preflight refusal
      sig do
        params(
          plan: String, node: String, model: T.nilable(String), local: T::Boolean, rework: T::Boolean,
          environment: T::Hash[String, T.nilable(String)],
        ).void
      end
      def build_node(plan, node, model: nil, local: false, rework: false, environment: ENV.to_h)
        plan_ref = parse_ref(plan)
        node_ref = parse_ref(node)
        @ui.frame("#{rework ? "Reworking" : "Building"} #{node_ref} of #{plan_ref}") do
          job = if local
            # The identity before the requester: a token with no login fails naming the setting, not on the bare read.
            identity = driver_identity(@ui)
            NodeJob.local(
              plan: plan_ref, node: node_ref, requester: Requester.new(logins: [viewer_login(@ui)]), driver: identity,
              driver_ref: node, model: model, rework: rework,
            )
          else
            NodeJob.from_environment(plan: plan_ref, node: node_ref, model: model, rework: rework, env: environment)
          end
          node_pass.call(job)
        end
      end

      # `dev plan build <ref> [--reach] [--dry] [--local [--jobs N]]
      # [--watch] [--model <id>] [--json]` — the driver (Orchestrator):
      # `graph --check` first, the hold on the ref lifted, then one
      # reconcile — every node of the selection derived, reported, and run
      # through the executor when its blockers are done or built —
      # repeated under `watch` while something is left to run, and the
      # tally. The selection is the ref's subtree (plans#104, *a build is
      # the ref's subtree*): a plan's nodes with an external blocker
      # waiting in place, a leaf alone on its blockers' open PRs, refused
      # naming the blocker when one has none. `reach` selects the subtree
      # plus every node it waits on, in whatever plan, and says which
      # plans it enters and what it runs there — as information, never a
      # question (dev#1163). The nodes run through the dispatched
      # executor — each a `workflow_dispatch` of the plan workflow stub in
      # its repo, to the `plan.runner` pool; every leaf of the tree at
      # any depth, a sub-plan derived and never started (plans#139, *one
      # driver per tree*) — and the driver exits after the pass, the
      # runs left to GitHub, unless `watch`, which passes again as each
      # run moves and at least every tick besides — this machine's
      # `plan.watch_tick` setting, thirty seconds unset (plans#136) — so a
      # mark made by hand on GitHub reaches the stream within it
      # (dev#1178); a driver
      # of the ref already running on GitHub is a refusal naming its run.
      # In a job, the run is this one's and the dispatch's `requester`
      # input, when set, is the ticking event's sender — one fallback of
      # each node's requester (dev#1298), which the driver derives per
      # node from its human assignees, else its plan's, else that sender,
      # else itself. The driver drives as one identity (plans#139,
      # DriverIdentity): this machine's `plan.driver`, else the token's
      # login — read once — and every dispatch carries it beside the
      # requester; a job whose App token has no login and no setting is
      # refused before anything is lifted. `json` is the plumbing form:
      # the NDJSON stream alone on `out`, the verb's own lines on `err`.
      #
      # Under `watch` — on a laptop, not in a job, not `dry` — the driver
      # is a process of its own (dev#1213): `dev plan drive
      # --dispatched`, started in a group it leads with its output in the
      # record's `driver.log`, and this verb a watcher over the record it
      # writes under the state home (dev#1155) — on a terminal, not
      # `json`, the board (`q` leaves the driver building; `dev plan
      # watch` re-attaches; `dev plan stop` ends it; the tally is printed
      # when the driver ends), off one the driver's log tailed byte for
      # byte, under `json` its stream. Ctrl-C at the watcher is forwarded
      # to the driver, whose tally names the runs left in flight: they
      # are GitHub's and go on. The refusal of a driver already running
      # comes before the driver is started, so it leaves no record.
      #
      # `local` runs the nodes on this machine instead, the driver a
      # process of its own the same way (dev#1161), its stop path ending
      # the passes. The driver's flags are this verb's: every ready node
      # runs at once unless `jobs` caps it — `--jobs N` first, else the
      # machine's `plan.jobs` (dev#1153) — `dry` says which cap is in
      # effect, and `local` implies `watch`. A retired setting still set
      # on this machine (`plan.driver_runner`) is said once, before
      # anything runs, and honoured nowhere.
      #
      # @param ref [String] the plan, sub-plan or leaf, as typed
      # @param reach [Boolean] follow the subtree's blockers into other plans
      # @param dry [Boolean] derive and report, run nothing, lift nothing
      # @param local [Boolean] run the nodes on this machine
      # @param jobs [Integer, nil] `--jobs N`, the cap on how many passes run at
      #   once under `local`; nil defers to `plan.jobs`, else no cap
      # @param watch [Boolean] stay alive while something is left to run
      # @param model [String, nil] the agent model for every node built
      # @param json [Boolean] stream NDJSON on `out`
      # @param out [IO, StringIO] where the stream goes
      # @param err [IO, StringIO] where the verb speaks under `json`
      # @param environment [Hash{String => String, nil}] the process environment
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [Dev::Settings::MissingSettingError] no pool configured to dispatch to
      # @raise [Dev::Settings::InvalidSettingError] a `plan.watch_tick` that is not a positive count of seconds
      # @raise [DriverIdentity::NotAssignableError] no identity to drive as: `plan.driver` unset under an App or bot token
      # @raise [ChecksFailedError] the validity rules found a failure
      # @raise [DriverRunningError] a driver of the ref is running on GitHub
      # @raise [DrivenByAnotherError] another identity drives the ref (plans#139)
      # @raise [HoldError] the claim or the hold did not read back as written
      # @raise [Orchestrator::BlockedLeafError] a bare build of a leaf whose blocker has no PR
      # @raise [DriverFailedError] the local driver ended without success
      sig do
        params(
          ref: String, reach: T::Boolean, dry: T::Boolean, local: T::Boolean, jobs: T.nilable(Integer), watch: T::Boolean,
          model: T.nilable(String), json: T::Boolean, out: T.any(IO, StringIO), err: T.any(IO, StringIO),
          environment: T::Hash[String, T.nilable(String)],
        ).void
      end
      def build(ref, reach: false, dry: false, local: false, jobs: nil, watch: false,
        model: nil, json: false, out: $stdout, err: $stderr, environment: ENV.to_h)
        issue = parse_ref(ref)
        ui = json ? Dev::NoUi.new(out: err) : @ui
        note_unused_aliases(ui)
        return watch_driver(issue, local:, reach:, dry:, jobs:, watch:, model:, json:, out:, err:, environment:, screen: board_screen(json:, dry:)) if local

        driver = DriverJob.from_environment(environment)
        # The settings before anything is read or lifted: no pool, or a tick that is not one, is a refusal with nothing touched.
        watch_tick = @settings.plan_watch_tick
        runner = @settings.plan_runner
        if watch && !dry && !driver.hosted?
          refuse_running_driver(ui.spin(graph_reading(issue)) { @graph_reader.reach(issue) }, @executor_factory.call(false, nil, err, ui, nil), ui)
          return watch_driver(issue, local:, reach:, dry:, jobs:, watch:, model:, json:, out:, err:, environment:, screen: board_screen(json:, dry:))
        end

        listener = T.let(json ? ->(event) { out.write(event.json) } : log_listener(issue, ui), Orchestrator::Listener)
        ui.frame("Building #{issue} (#{selection_name(reach)})") do
          graph = check_before_build(issue, listener, ui)
          executor = @executor_factory.call(false, nil, err, ui, nil)
          refuse_running_driver(graph, executor, ui) if !dry && !driver.hosted?
          # Who drives is settled before anything is lifted — a refusal leaves the marks as they were.
          identity = driver_identity(ui)
          drive_from(issue, identity, graph, listener, ui, dry:)
          orchestrator = Orchestrator.new(
            graph_reader: @graph_reader, executor: executor, issues: @issues, listener: listener, driver: identity,
            runner: runner, watch_tick: watch_tick, reach: reach, model: model, dry: dry,
            driver_run: driver.run_url, meter: @meter, sleeper: @sleeper, tick_lock: tick_lock(ui), sender: driver.sender,
            claim: claim(dry),
          )
          note_departures(orchestrator, issue, ui) if reach
          orchestrator.run(issue, watch: !dry && watch)
        end
      end

      # `dev plan drive <ref> --record <id> [--dispatched] [--reach]
      # [--dry] [--jobs N] [--watch] [--model <id>] [--paused]` — the
      # driver itself (dev#1161): `build`'s loop, run by the process
      # `build` starts for it, never by hand — the one driver of the
      # whole tree, every leaf at any depth its own (plans#139); no
      # driver ever starts another. It writes its record under `record`
      # — the id its watcher minted — its facts first, every event onto
      # the stream and onto its own output as the log (its stdout is the
      # record's `driver.log`, opened by the watcher). Without
      # `dispatched` it is `build --local`'s: the nodes run on this
      # machine, each pass's output to its log, every ready node at once
      # unless capped (dev#1153); `watch` is implied, and said to be
      # unless given. Stopped — Ctrl-C forwarded by its
      # watcher, `dev plan stop` — the orchestrator ends the passes and
      # writes the tally as the last pass left it, and the driver ends on
      # it as on any tally. Under `dispatched` it is `build --watch`'s
      # (dev#1213): the nodes go to the pools as the in-process verb
      # sends them, and a stop leaves the runs in flight to GitHub, the
      # tally naming them as continuing. The record's `paused` flag is
      # the orchestrator's one reader of the kind (dev#1225): read before
      # every pass starts anything, and written before the first pass
      # under `paused`, so a driver started that way derives and reports
      # and dispatches nothing until the flag lifts. The record's rework
      # requests are the orchestrator's too (dev#1334): a request on a
      # built node whose PR is 💥 or ❌ dispatches `build-node --rework`,
      # cleared as it does; one on a PR that is a base again is dropped
      # and said. A driver started
      # paused is the opener's (`dev plan open`, dev#1227): the ref's
      # marks are not lifted — a held plan opens held — and a check
      # failure is said on the stream, where the board draws it, not a
      # refusal: nothing dispatches under the flag, and the board refuses
      # `b` while a failure stands. An `attended` driver — one a board
      # sits over (dev#1232) — idles at a lull instead of ending, since
      # the board's `q` ends it; the record says which, for a watcher that
      # re-attaches. A dispatched driver is never attended: its watcher
      # prints and its lull has nobody to end it. Before any of it, the
      # stale records and the released locks on this machine are swept
      # (dev#1196), and with them the plan files a driver left under
      # `.cursor/plans/` past the same TTL that nobody edited (plans#137).
      #
      # The driver leaves the plan on the machine (plans#137, *`open`
      # pulls the reach; the driver keeps it fresh*): before its first
      # pass it writes every node its walk reached — the plan's, its
      # sub-plans', the blockers outside it — as the pulled plan file
      # `dev plan pull` would write under `.cursor/plans/`, and after
      # every pass it rewrites each file's header from what the pass
      # read, a body the operator edited kept; the directory is the
      # `LocalStore` a board derives from. `dry` writes none: it derives
      # and reports and changes nothing.
      #
      # @param ref [String] the plan, sub-plan or leaf, as typed
      # @param record [String] the dispatch id the record is written under
      # @param dispatched [Boolean] run the nodes on the pools, not this machine
      # @param reach [Boolean] follow the subtree's blockers into other plans
      # @param dry [Boolean] derive and report, run nothing, lift nothing
      # @param jobs [Integer, nil] `--jobs N`; nil defers to `plan.jobs`, else no cap
      # @param watch [Boolean] whether the watcher said `--watch`: implied either way
      # @param model [String, nil] the agent model for every node built
      # @param paused [Boolean] start paused: the flag written before the
      #   first pass, the ref's marks kept, a check failure shown and not refused
      # @param attended [Boolean] a board sits over the driver: idle at a
      #   lull while a member is open, instead of ending there
      # @param environment [Hash{String => String, nil}] the process environment
      # @return [void]
      # @raise [UsageError] a malformed ref, or `attended` with `dispatched`
      # @raise [Dev::Settings::InvalidSettingError] a `plan.jobs` that is not a positive count, or a
      #   `plan.watch_tick` that is not a positive count of seconds
      # @raise [ProjectPolicy::MalformedPolicyError] a local driver over a dev.yml whose `plan:` block it cannot read
      # @raise [DriverIdentity::NotAssignableError] no identity to drive as: `plan.driver` unset under an App or bot token
      # @raise [ChecksFailedError] the validity rules found a failure, and the driver is not paused
      # @raise [DrivenByAnotherError] another identity drives the ref, and the driver is not paused (plans#139)
      # @raise [HoldError] the claim or the hold did not read back as written
      # @raise [Orchestrator::BlockedLeafError] a bare build of a leaf whose blocker has no PR
      # @raise [Dev::Settings::MissingSettingError] under `dispatched`, no pool configured to dispatch to
      # @raise [BuildStoppedError] stopped before the first pass
      # @raise [ReachMirror::NoSyncPointError] a node the store reads without `updated_at`
      sig do
        params(
          ref: String, record: String, dispatched: T::Boolean, reach: T::Boolean, dry: T::Boolean, jobs: T.nilable(Integer),
          watch: T::Boolean, model: T.nilable(String), paused: T::Boolean, attended: T::Boolean,
          environment: T::Hash[String, T.nilable(String)],
        ).void
      end
      def drive(ref, record:, dispatched: false, reach: false, dry: false, jobs: nil, watch: false, model: nil, paused: false,
        attended: false, environment: ENV.to_h)
        issue = parse_ref(ref)
        # An unattended driver asked to idle is a driver nobody ends; the dispatched one's watcher only prints.
        raise UsageError, "#{ref}: a dispatched driver cannot be attended — nothing at its lull would end it" if attended && dispatched

        driver = DriverJob.from_environment(environment)
        watch_tick = @settings.plan_watch_tick
        cap = jobs_cap(jobs)
        runner = dispatched ? @settings.plan_runner : LOCAL_RUNNER
        # Who drives is settled before the record is written: a token with no login fails the identity with the
        # setting to fix (plans#139).
        identity = driver_identity(@ui)
        # The identity is one of the record's facts (dev#1338): the rework rule names whose commits are its own —
        # the driver's, as its passes' `Driver` trailer names it (dev#1298).
        rework_rule = dispatched ? nil : ReworkRule.new(cap: ProjectPolicy.load(@project_root).rework_cap, identity: identity.login)
        sweep_records
        facts = BuildRecord::Driver.new(
          ref: issue, pid: Process.pid, command: build_command(issue, local: !dispatched, reach:, dry:, jobs:, model:, paused:),
          started_at: Time.now, checkout: @project_root, attended: attended, reach: reach, local: !dispatched, rework: rework_rule,
          identity: identity,
        )
        written = build_records.create(id: record, driver: facts)
        written.pause if paused
        log = log_listener(issue, @ui)
        listener = T.let(
          lambda do |event|
            written.append(event)
            log.call(event)
          end,
          Orchestrator::Listener,
        )
        @ui.frame("Building #{issue} (#{selection_name(reach)})") do
          @ui.note("{{i}} --local implies --watch: a node finishes inside this process.") if !watch && !dry && !dispatched
          @ui.note("jobs: #{cap}") if dry && !dispatched
          graph = check_before_build(issue, listener, @ui, refuse: !paused)
          # Silent: the files are the fact, and the driver's log is the stream's render alone (dev#1155).
          @reach_mirror.refresh(graph) unless dry
          executor = @executor_factory.call(!dispatched, cap.limit, $stderr, @ui, written)
          # The opener claims and lifts nothing: a plan opens as it is, for the operator to claim by `b` or resume by key or by verb.
          drive_from(issue, identity, graph, listener, @ui, dry:) unless paused
          orchestrator = Orchestrator.new(
            graph_reader: @graph_reader, executor: executor, issues: @issues, listener: listener, driver: identity,
            runner: runner, watch_tick: watch_tick, reach: reach, model: model,
            dry: dry, driver_run: driver.run_url, paused: -> { written.paused? }, attended: attended, meter: @meter,
            refresh: pass_refresh(dry), sleeper: @sleeper, wake: -> { written.woken_at },
            rework_rule: rework_rule, rework_ledger: rework_rule && ReworkLedger.new(issues: @issues),
            tick_lock: tick_lock(@ui), claim: claim(dry),
          )
          note_departures(orchestrator, issue, @ui) if reach
          orchestrator.run(issue, watch: !dry)
        end
      rescue Interrupt
        # Before the orchestrator's loop there is nothing to stop and no pass to tally.
        raise BuildStoppedError, "#{issue}: stopped before its first pass — nothing ran"
      end

      # `dev plan stop <ref> | <dispatch id>` — stop a driver left
      # building (dev#1161): the newest build of the ref, or the build
      # by id, sent the interrupt its watcher's Ctrl-C would be, its
      # tally waited for and printed — a dispatched driver's naming the
      # runs it leaves to GitHub (dev#1213). A build whose driver is not
      # running — finished, or gone without a tally — is a refusal.
      #
      # @param ref [String] a ref as typed, or a dispatch id
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [NoBuildError] nothing on this machine built the ref, or has the id
      # @raise [DriverNotRunningError] the build's driver is not running, or ended without a tally
      sig { params(ref: String).void }
      def stop(ref)
        record = find_build(ref)
        status = record.status
        unless status == BuildRecord::Status::Running
          raise DriverNotRunningError, "no driver of #{record.driver.ref} is running — build #{record.id} is #{status.serialize}"
        end

        @ui.frame("Stopping #{record.driver.ref}") do
          @drivers.interrupt(record.driver.pid)
          tally = @ui.spin("Stopping driver #{record.driver.pid} (#{record.id}) and waiting for its tally") { await_tally(record) }
          if tally.nil?
            raise DriverNotRunningError,
              "the driver of #{record.driver.ref} ended without a tally — its log: #{record.driver_log_path}"
          end

          say_tally(tally, from: record.driver.ref.owner_repo)
        end
      end

      # `dev plan watch [<ref> | <dispatch id>]` — this machine's builds,
      # from the records every driver started here leaves (dev#1155):
      # `build --local`'s and `build --watch`'s alike (dev#1213).
      # Without an argument, the listing: one row per record, newest
      # first — the ref, when it started, whether it is running (its
      # passes counted as their run records stand, dev#1179; `paused`
      # instead when its flag is set, dev#1225), finished (with the
      # tally's counts) or abandoned (the driver died without a tally;
      # its last event's time, then its passes), its id, and its age
      # since its last write — with *next build removes it* on a
      # finished or abandoned record past the cache TTL (dev#1196). With a ref, the board
      # of the newest build of that ref; with an id, that build's —
      # following while the driver runs, frozen at its tally after, `q`
      # to leave. The board needs a terminal.
      #
      # @param ref [String, nil] a ref as typed, or a dispatch id
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [NoBuildError] nothing on this machine built the ref, or has the id
      # @raise [NoTerminalError] a board asked for off a terminal
      sig { params(ref: T.nilable(String)).void }
      def watch(ref = nil)
        return list_builds if ref.nil?

        record = find_build(ref)
        screen = @screen_factory.call
        raise NoTerminalError, "`dev plan watch #{ref}` draws a board: it needs a terminal" if screen.nil?

        sit_at_board(screen, record)
      end

      # `dev plan open <ref> [--reach] [--local]` — the plan on the
      # terminal (plans#133, dev#1227): a driver of the ref started
      # paused and the board over it, as `build` opens it driving. The
      # driver picks its executor as `build`'s does (dev#1238): it
      # dispatches each node to its repo's plan workflow, or runs it on
      # this machine under `--local`; the refusals before anything
      # starts are `build --watch`'s — no pool configured, a driver of
      # the ref running on GitHub. The driver runs the validity checks as
      # `build` does and derives every node, and dispatches nothing until
      # `b` lifts its flag; a check failure is a `✗` row on the board,
      # not a refusal, and the ref's marks are kept — a held plan opens
      # held, `r` on a node lifts its own, `dev plan resume <ref>` the
      # plan's. Opening is looking (plans#139, *driving is claiming*;
      # dev#1300): the verb claims nothing — on a plan nobody drives the
      # footer says `b` claims and drives; on a plan another identity
      # drives the board is in observe mode, every node derived and
      # drawn, that relay's runs listed by name, nothing dispatched on
      # any pass, the footer naming the owner and `b` refused naming
      # them, while `h` and `r` still write the label. `q` with nothing
      # in flight ends the driver, nothing
      # dispatched and nothing written to GitHub, its tally printed; with
      # a pass in flight `q` detaches as on any build, the driver listed
      # by `dev plan watch`. A ref whose driver is already running on
      # this machine re-attaches to that driver's board, as `watch <ref>`
      # does, rather than starting a second one. Off a terminal the verb
      # refuses before starting anything, naming the printing verb:
      # `graph` prints the plan, and is what an agent reads.
      #
      # @param ref [String] the plan, sub-plan or leaf, as typed
      # @param reach [Boolean] open the subtree plus what it waits on, across plans
      # @param local [Boolean] run the nodes on this machine, else dispatch each to the pools
      # @param environment [Hash{String => String, nil}] the process environment
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [NoTerminalError] no terminal to draw on
      # @raise [Dev::Settings::MissingSettingError] without `local`, no pool configured to dispatch to
      # @raise [DriverRunningError] without `local`, a driver of the ref already running on GitHub
      # @raise [DriverFailedError] the driver ended without success
      sig { params(ref: String, reach: T::Boolean, local: T::Boolean, environment: T::Hash[String, T.nilable(String)]).void }
      def open(ref, reach: false, local: false, environment: ENV.to_h)
        issue = parse_ref(ref)
        screen = @screen_factory.call
        raise NoTerminalError, "dev plan open needs a terminal — dev plan graph #{ref} prints the plan" if screen.nil?

        running = build_records.newest(issue)
        if running && running.status == BuildRecord::Status::Running
          sit_at_board(screen, running)
          return
        end

        note_unused_aliases(@ui)
        unless local
          # The pool before anything is read: no pool is a refusal with nothing started.
          @settings.plan_runner
          refuse_running_driver(@ui.spin(graph_reading(issue)) { @graph_reader.reach(issue) }, @executor_factory.call(false, nil, $stderr, @ui, nil), @ui)
        end
        watch_driver(
          issue, local: local, reach: reach, dry: false, jobs: nil, watch: true, model: nil, json: false, out: $stdout, err: $stderr,
          environment: environment, screen: screen, paused: true,
        )
      end

      # `dev plan hold <ref>` — put the `held` label on an issue: a held
      # node is never run, a held plan holds every node under it
      # (plans#104, *readiness and holds are one flag*). The act is
      # `BoardActs#hold`, the board's `h`; this renders its result.
      #
      # @param ref [String] as typed
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [HoldError] the label did not read back, or the store refused it
      sig { params(ref: String).void }
      def hold(ref)
        issue = parse_ref(ref)
        @ui.frame("Holding #{issue}") do
          acted = acted(@ui.spin("Putting `#{Node::HELD_LABEL}` on #{issue}") { @board_acts.hold(issue) })
          if acted.written
            @ui.note("{{v}} #{acted.line} — `dev plan resume #{issue}` or `dev plan build #{issue}` lifts it.")
          else
            @ui.note("{{v}} #{acted.line}.")
          end
        end
      end

      # `dev plan resume <ref>` — take `held` and `failed` off an issue,
      # whichever it carries, one readback each, and say which (plans#133,
      # *the failure is a mark on the node*: the exit from a hold and from
      # a failure is the one act "this node may run"). The act is
      # `BoardActs#resume`, the board's `r`; this renders its result.
      #
      # @param ref [String] as typed
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [HoldError] a label did not lift, or the store refused it
      sig { params(ref: String).void }
      def resume(ref)
        issue = parse_ref(ref)
        @ui.frame("Resuming #{issue}") do
          acted = acted(@ui.spin("Lifting the marks on #{issue}") { @board_acts.resume(issue) })
          @ui.note("{{v}} #{acted.line}.")
        end
      end

      # `dev plan rework <node>` — ask a rework of the node (plans#128,
      # *a hand's request is the `rework` label on the node*): a
      # `build-node --rework` pass on its 💥 conflicting or ❌ red PR at
      # the next pass of whichever driver derives it. The act is
      # `BoardActs#rework`, the `rework` label put on the node and read
      # back; this renders the result. No driver is looked for: the
      # label waits on the node for one.
      #
      # @param ref [String] the node, as typed
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [HoldError] the act refused: no open PR, a PR that is a base, the store's or the readback's words
      sig { params(ref: String).void }
      def rework(ref)
        node = parse_ref(ref)
        @ui.frame("Asking a rework of #{node}") do
          acted = acted(@ui.spin("Putting `#{Node::REWORK_LABEL}` on #{node}") { @board_acts.rework(node) })
          @ui.note("{{v}} #{acted.line}.")
        end
      end

      # `dev plan apply-workflows <owner/repo#n | url> [--dry]` — push the
      # workflow patch a pass withheld under the App identity (dev#1181)
      # with the operator's own credentials: the patch is read off the
      # newest comment carrying one — the pass's, under its marker, on
      # the PR or on the node the PR's body names; ai-flow's `the patch`
      # block too, until ai-flow adopts the marker — applied in a
      # throwaway worktree of this machine's checkout stood on the PR's
      # head (`git apply --index`), committed as the operator, pushed
      # fast-forward onto the head, and the `workflows-patch` label
      # lifted. A patch that does not apply, or a push refused, keeps the
      # worktree and names it. A merged PR is refused: its head is gone
      # from under the patch. `dry` prints the files the patch touches and
      # the patch, and changes nothing.
      #
      # @param ref [String] the PR, as `owner/repo#n`, `repo#n`, `n`, or its URL
      # @param dry [Boolean] print the patch, push nothing
      # @return [void]
      # @raise [UsageError] a malformed ref
      # @raise [PullRequestMergedError] the PR merged
      # @raise [NoWorkflowsPatchError] no comment carries a patch
      # @raise [NoCheckoutError] this machine has no checkout of the PR's repo
      # @raise [PatchRejectedError] the patch does not apply on the head
      # @raise [PushRefusedError] the push was refused
      # @raise [LabelError] the label did not lift
      sig { params(ref: String, dry: T::Boolean).void }
      def apply_workflows(ref, dry: false)
        pull = parse_pull_ref(ref)
        @ui.frame("Applying the workflow patch of #{pull}") do
          detail = @ui.spin("Reading #{pull}") { @pull_requests.fetch(pull_url(pull)) }
          if detail.merged
            raise PullRequestMergedError, "#{detail.html_url} is merged — its head is gone from under the patch; open the workflow change as a PR of its own"
          end

          patch = @ui.spin("Reading the patch off the comments") { workflows_patch_of(pull, detail) }
          if dry
            @ui.note("would apply the patch onto #{detail.head} and push it as you — touches #{patch.files.join(", ")}:")
            patch.diff.each_line(chomp: true) { |line| @ui.echo(line) }
          else
            push_workflows_patch(pull, detail, patch)
            lift_patch_label(pull)
            @ui.note("{{v}} pushed the workflow patch onto #{detail.head} — #{detail.html_url}")
          end
        end
      end

      private

      # @param text [String] a PR as typed: a ref, or `https://github.com/<owner>/<repo>/pull/<n>`
      # @return [IssueRef] the PR's coordinate
      # @raise [UsageError] a malformed ref
      sig { params(text: String).returns(IssueRef) }
      def parse_pull_ref(text)
        match = GithubPullRequests::PULL_URL.match(text)
        return parse_ref(text) unless match

        IssueRef.new(owner_repo: T.must(match[:owner_repo]), number: Integer(T.must(match[:number])))
      end

      # @param pull [IssueRef] a PR's coordinate
      # @return [String] its page
      sig { params(pull: IssueRef).returns(String) }
      def pull_url(pull)
        "https://github.com/#{pull.owner_repo}/pull/#{pull.number}"
      end

      # The newest comment carrying a patch, over the PR's comments and
      # the node's — comment ids grow GitHub-wide, so newest is by id.
      #
      # @param pull [IssueRef]
      # @param detail [GithubPullRequests::Detail]
      # @return [WorkflowsPatch]
      # @raise [NoWorkflowsPatchError]
      sig { params(pull: IssueRef, detail: GithubPullRequests::Detail).returns(WorkflowsPatch) }
      def workflows_patch_of(pull, detail)
        refs = [pull, node_of_pull(pull, detail)].compact.uniq
        comments = refs.flat_map { |issue| @issues.comments(issue) }.sort_by(&:id).reverse
        patch = comments.lazy.filter_map { |comment| WorkflowsPatch.in_comment(comment.body) }.first
        return patch if patch

        raise NoWorkflowsPatchError,
          "no workflow patch in the comments of #{refs.join(" or ")} — none was withheld, or it was applied already"
      end

      # @param pull [IssueRef]
      # @param detail [GithubPullRequests::Detail]
      # @return [IssueRef, nil] the node the PR implements: dev's stamp, else ai-flow's marker; nil for a hand's PR
      sig { params(pull: IssueRef, detail: GithubPullRequests::Detail).returns(T.nilable(IssueRef)) }
      def node_of_pull(pull, detail)
        BuildStamp.parse(detail.body).node
      rescue BuildStamp::MalformedStampError
        ForkPointMarker.node_in(detail.body, repo: pull.owner_repo)
      end

      # Apply, commit as the operator, push fast-forward, remove the
      # worktree; a refusal at the apply or the push keeps it, named.
      #
      # @return [void]
      # @raise [NoCheckoutError, PatchRejectedError, PushRefusedError]
      sig { params(pull: IssueRef, detail: GithubPullRequests::Detail, patch: WorkflowsPatch).void }
      def push_workflows_patch(pull, detail, patch)
        checkout = checkout_of(pull.owner_repo)
        branch = format(APPLY_WORKFLOWS_BRANCH, number: pull.number)
        worktree = @ui.spin("Adding a worktree on #{detail.head}") do
          checkout.prepare(number: pull.number, branch: branch, bases: [detail.head], default_branch: detail.head)
        end
        apply_patch(worktree, detail, patch)
        worktree.commit(APPLY_WORKFLOWS_MESSAGE, identity: {})
        push_applied(worktree, detail)
        checkout.remove(worktree)
      end

      # @return [void]
      # @raise [PatchRejectedError] naming the worktree kept
      sig { params(worktree: NodeWorktree, detail: GithubPullRequests::Detail, patch: WorkflowsPatch).void }
      def apply_patch(worktree, detail, patch)
        @ui.spin("Applying the patch (#{patch.files.join(", ")})") { worktree.apply(patch.diff) }
      rescue Dev::Lifecycle::Git::CommandFailedError => e
        raise PatchRejectedError, "the patch does not apply on #{detail.head} — worktree kept at #{worktree.path}: #{e.message}"
      end

      # @return [void]
      # @raise [PushRefusedError] naming the worktree kept
      sig { params(worktree: NodeWorktree, detail: GithubPullRequests::Detail).void }
      def push_applied(worktree, detail)
        @ui.spin("Pushing onto #{detail.head} as you") { worktree.push_onto(detail.head) }
      rescue Dev::Lifecycle::Git::CommandFailedError => e
        raise PushRefusedError, "the push onto #{detail.head} was refused — worktree kept at #{worktree.path}: #{e.message}"
      end

      # @param owner_repo [String]
      # @return [NodeCheckout] this machine's checkout of the repo
      # @raise [NoCheckoutError]
      sig { params(owner_repo: String).returns(NodeCheckout) }
      def checkout_of(owner_repo)
        checkouts.checkout(owner_repo) ||
          raise(NoCheckoutError, "this machine has no checkout of #{owner_repo} — `dev clone #{owner_repo}` first")
      end

      # `workflows-patch` off the PR, judged by the labels read back; a PR
      # without it (ai-flow's) has nothing to lift.
      #
      # @param pull [IssueRef]
      # @return [void]
      # @raise [LabelError]
      sig { params(pull: IssueRef).void }
      def lift_patch_label(pull)
        label = PullRequest::WORKFLOWS_PATCH_LABEL
        return unless @ui.spin("Reading #{pull}'s labels") { @issues.labels(pull) }.include?(label)

        after = @ui.spin("Lifting `#{label}`") { @issues.remove_label(pull, label) }
        raise LabelError, "#{pull} still carries `#{label}` after the write" if after.include?(label)
      end

      # The validity rules before anything runs; a failure ends the verb
      # before the first derivation, each finding said as an event of the
      # stream first — unless the caller dispatches nothing anyway (the
      # opener's paused driver, dev#1227), where the failure is said once
      # and the findings stand on the board, which refuses `b` while one
      # does. A verb that goes on says no finding here: every pass of the
      # driver says the run's findings itself (plans#121), so they would
      # only be said twice.
      #
      # @param issue [IssueRef]
      # @param listener [Proc]
      # @param ui [Dev::Ui]
      # @param refuse [Boolean] whether a failure ends the verb
      # @return [Reach] the ref's reach, as checked
      # @raise [ChecksFailedError] a failure, under `refuse`
      sig { params(issue: IssueRef, listener: Orchestrator::Listener, ui: Dev::Ui, refuse: T::Boolean).returns(Reach) }
      def check_before_build(issue, listener, ui, refuse: true)
        reach = ui.spin(graph_reading(issue)) { @graph_reader.reach(issue) }
        checks = Checks.new(reach: reach).call
        failures = checks.count(&:failure?)
        return reach if failures.zero?

        plural = failures == 1 ? "" : "s"
        verdict = "#{reach.scope}: #{failures} check failure#{plural} — the plan does not build until fixed"
        unless refuse
          ui.note("{{x}} #{verdict}; the board refuses `b` while a failure stands")
          return reach
        end

        checks.each { |check| listener.call(BuildEvent::CheckFinding.new(check: check, plan: reach.scope)) }
        raise ChecksFailedError, verdict
      end

      # A laptop driver of a plan GitHub is already driving would only
      # converge on the runs that driver makes: it refuses and points at
      # the run (plans#104, *a laptop driver is outside every group*). A
      # leaf has no driver run — its run is the node's own, which the
      # derivation reads — and a hosted driver is inside the plan's
      # concurrency group, deduplicated by GitHub before it started.
      #
      # @param reach [Reach] the ref's reach
      # @param executor [Executor] where the ref's run is read
      # @param ui [Dev::Ui]
      # @return [void]
      # @raise [DriverRunningError]
      sig { params(reach: Reach, executor: Executor, ui: Dev::Ui).void }
      def refuse_running_driver(reach, executor, ui)
        root = T.must(reach.root)
        plan = reach.plans[root]
        return if plan.nil? || plan.leaf?

        run = ui.spin("Reading whether a driver of #{root} is running") { executor.status([root])[root] }
        return unless run&.in_flight?

        raise DriverRunningError,
          "a driver of #{root} is #{run.status.serialize.tr("_", " ")} on GitHub — #{run.url}; " \
            "it dispatches the plan's nodes as they become ready. Watch it there."
      end

      # The token's login, read from GitHub once per process under a spinner
      # — the one read that names a `build-node --local` pass's requester
      # and, under no `plan.driver`, the identity this machine drives as.
      #
      # @param ui [Dev::Ui]
      # @return [String]
      # @raise [Issues::Error] the token has no user login (an App installation's)
      sig { params(ui: Dev::Ui).returns(String) }
      def viewer_login(ui)
        @viewer_login ||= ui.spin("Reading who you are on GitHub") { @issues.viewer_login }
      end

      # The identity this driver drives as (plans#139): `plan.driver` from
      # the settings layers, else the token's login — asked for only when
      # the setting is silent, so a hosted driver with the system file
      # installed asks GitHub nothing.
      #
      # @param ui [Dev::Ui]
      # @return [DriverIdentity]
      # @raise [DriverIdentity::NotAssignableError] unset under a token with no user login, or a bot's
      sig { params(ui: Dev::Ui).returns(DriverIdentity) }
      def driver_identity(ui)
        DriverIdentity.resolve(declared: @settings.plan_driver) { viewer_login(ui) }
      end

      # How a `--reach` driver claims a blocker outside the subtree at
      # the moment it would start it (plans#139, *driving is claiming*):
      # the assignee write through the port, answered with the assignees
      # read back. A dry driver claims nothing.
      #
      # @param dry [Boolean]
      # @return [Orchestrator::Claim, nil] nil under `dry`
      sig { params(dry: T::Boolean).returns(T.nilable(Orchestrator::Claim)) }
      def claim(dry)
        return nil if dry

        ->(ref, identity) { @issues.assign(ref, identity.login) }
      end

      # Drive from the ref the operator gave (plans#139, *driving is
      # claiming*), through the act the board's `b` is: claimed for the
      # identity when nobody drives it, said in one line; refused,
      # naming the login, when another identity does — the ref's row on
      # the stream first, so a `--json` reader sees whose it is; the hold
      # lifted and `failed` cleared on it — and on nothing the build
      # recurses into (plans#104, *only the ref a human gave is lifted*;
      # plans#133, a build of the ref is the retry that also starts the
      # node). Dry: said, not done.
      #
      # @param issue [IssueRef]
      # @param identity [DriverIdentity] the identity driving
      # @param reach [Reach] the ref's reach, as just read
      # @param listener [Orchestrator::Listener] where the refusal's state event goes
      # @param ui [Dev::Ui]
      # @param dry [Boolean]
      # @return [void]
      # @raise [DrivenByAnotherError] another identity drives the ref
      # @raise [HoldError] the claim or a mark did not read back as written, or the store refused the write
      sig { params(issue: IssueRef, identity: DriverIdentity, reach: Reach, listener: Orchestrator::Listener, ui: Dev::Ui, dry: T::Boolean).void }
      def drive_from(issue, identity, reach, listener, ui, dry:)
        return say_dry_drive(issue, identity, reach, ui) if dry

        # No record: a verb's driver is this process, un-paused, with nobody to wake.
        result = ui.spin("Driving from #{issue}") { @board_acts.drive(issue, identity: identity, reach: reach) }
        driver = result.is_a?(BoardActs::Refused) ? result.driver : nil
        if driver
          # The refused ref's row, as the marks derive it, its driver column naming whose it is (plans#139).
          derived = Derivation.new(reach: reach).of(issue)
          listener.call(BuildEvent::NodeState.new(node: reach.node(issue), derived: derived, run: nil, external: false, driver: driver))
        end
        done = acted(result)
        claimed = done.claimed
        ui.note("{{v}} claimed #{issue} for `#{claimed.login}` — its driver until released") if claimed
        done.lifted.each { |mark| ui.note(mark.lifted(issue)) }
      end

      # What a dry build would write to the ref: the claim, or whose the
      # ref is; each mark it would lift.
      #
      # @param issue [IssueRef]
      # @param identity [DriverIdentity] the identity that would drive
      # @param reach [Reach] the ref's reach, as just read
      # @param ui [Dev::Ui]
      # @return [void]
      sig { params(issue: IssueRef, identity: DriverIdentity, reach: Reach, ui: Dev::Ui).void }
      def say_dry_drive(issue, identity, reach, ui)
        driver = reach.driver_of(issue)
        if driver.nil?
          ui.note("{{i}} would claim #{issue} for `#{identity.login}`")
        elsif driver != identity
          ui.note("{{i}} #{issue} is driven by `#{driver.login}` — a build would refuse")
        end
        labels = ui.spin("Reading #{issue}'s labels") { @issues.labels(issue) }
        ResumableMark::ALL.select { |mark| labels.include?(mark.label) }.each { |mark| ui.note(mark.dry(issue)) }
      end

      # An act's result as done — a verb ends on a refusal, the store's
      # or the readback's words the error's.
      #
      # @param result [BoardActs::Acted, BoardActs::Refused]
      # @return [BoardActs::Acted]
      # @raise [DrivenByAnotherError] the act was refused because another identity drives the ref
      # @raise [HoldError] the act was refused for any other reason
      sig { params(result: BoardActs::Result).returns(BoardActs::Acted) }
      def acted(result)
        return result if result.is_a?(BoardActs::Acted)
        raise DrivenByAnotherError, result.line if result.driver

        raise HoldError, result.line
      end

      # Before a `--reach` build's first pass: the plans it enters beyond
      # the ref's subtree and the nodes it runs there, said once each as
      # information — and, apart, the plans it waits on because another
      # identity drives the blocker there (plans#139, *driving is
      # claiming*), the owner named. Nothing is asked — the flag was the
      # answer (dev#1163).
      #
      # @param orchestrator [Orchestrator]
      # @param issue [IssueRef]
      # @param ui [Dev::Ui]
      # @return [void]
      sig { params(orchestrator: Orchestrator, issue: IssueRef, ui: Dev::Ui).void }
      def note_departures(orchestrator, issue, ui)
        departures = ui.spin("Reading what #{issue} waits on beyond its subtree") { orchestrator.departures(issue) }
        from = issue.owner_repo
        departures.each do |plan, departure|
          runs = departure.runs.map { |ref| ref.relative_to(from) }
          ui.note("{{i}} enters #{plan.relative_to(from)} — runs #{runs.join(", ")}") unless runs.empty?
          waits = departure.waits_on.map { |ref, driver| "#{ref.relative_to(from)} (driven by `#{driver.login}`)" }
          ui.note("{{i}} waits on #{plan.relative_to(from)} — #{waits.join(", ")}") unless waits.empty?
        end
      end

      # Before a build or an open starts anything: each retired setting
      # still set on this machine (`plan.driver_runner`, plans#139), said
      # once as a warning through the settings port's report — honoured
      # nowhere, dropped next release.
      #
      # @param ui [Dev::Ui]
      # @return [void]
      sig { params(ui: Dev::Ui).void }
      def note_unused_aliases(ui)
        @settings.unused_aliases.each { |unused| ui.note("{{!}} #{unused.line}") }
      end

      # The default executor: a `workflow_dispatch` of the plan workflow
      # per node, in the node's repo, the runs read off GitHub's listing.
      #
      # @param err [IO, StringIO] where the queue report goes
      # @return [Executor]
      sig { params(err: T.any(IO, StringIO)).returns(Executor) }
      def actions_executor(err)
        ActionsExecutor.new(workflow_runs: @workflow_runs, runs: @runs, err: err)
      end

      # The cap on a `--local` build's concurrent passes: `--jobs` when
      # given, else the machine's `plan.jobs` — read only then, so a
      # setting the flag overrides is never what refuses — else none.
      #
      # @param jobs [Integer, nil] `--jobs N`
      # @return [JobsCap]
      # @raise [Dev::Settings::InvalidSettingError] a `plan.jobs` that is not a positive count
      sig { params(jobs: T.nilable(Integer)).returns(JobsCap) }
      def jobs_cap(jobs)
        JobsCap.resolve(flag: jobs, setting: jobs ? nil : @settings.plan_jobs)
      end

      # The `--local` executor: `build-node` in a subprocess per node, in
      # this machine's checkouts, each pass's output echoed through the
      # build's Ui — the verb's own, or the plain one on `err` under
      # `--json` — and written to its log under the driver's record.
      #
      # @param jobs [Integer, nil] the cap; nil for none
      # @param ui [Dev::Ui]
      # @param record [BuildRecord]
      # @return [Executor]
      sig { params(jobs: T.nilable(Integer), ui: Dev::Ui, record: BuildRecord).returns(Executor) }
      def in_process_executor(jobs, ui, record)
        InProcessExecutor.new(checkouts: checkouts, ui: ui, jobs: jobs, record: record, locks: node_locks)
      end

      # This machine's checkouts, resolved on first use: the search root
      # is this machine's, so the default goes through the guard.
      #
      # @return [Checkouts]
      sig { returns(Checkouts) }
      def checkouts
        @checkouts ||= HostProbeGuard.probe("the search root (Checkouts.default_search_root)", inject: "checkouts:") do
          Checkouts.new(project_root: @project_root, origin_repo: @workspace.origin_repo, repository_locks: repository_locks, waiting: repository_wait)
        end
      end

      # This machine's build records, resolved on first use: the state
      # home is this machine's, so the default goes through the guard.
      #
      # @return [BuildRecords]
      sig { returns(BuildRecords) }
      def build_records
        @build_records ||= HostProbeGuard.probe("the state home (BuildRecords.default_root)", inject: "build_records:") do
          BuildRecords.new(root: BuildRecords.default_root(env: ENV.to_h))
        end
      end

      # This machine's per-node locks, resolved on first use as the
      # records are: the one dir the local executor takes them under and
      # a starting driver sweeps.
      #
      # @return [IssueLocks]
      sig { returns(IssueLocks) }
      def node_locks
        @node_locks ||= HostProbeGuard.probe("the state home (IssueLocks.nodes_dir)", inject: "node_locks:") do
          IssueLocks.new(dir: IssueLocks.nodes_dir(env: ENV.to_h))
        end
      end

      # This machine's per-plan tick locks (plans#139), resolved on first
      # use as the node locks are: the one dir a local driver holds its
      # plan under for each pass and a starting driver sweeps. Their own
      # dir, not the node locks': a leaf built alone is its own plan, and
      # one file for both would have the pass's hold refuse the node's.
      #
      # @return [IssueLocks]
      sig { returns(IssueLocks) }
      def tick_locks
        @tick_locks ||= HostProbeGuard.probe("the state home (IssueLocks.ticks_dir)", inject: "tick_locks:") do
          IssueLocks.new(dir: IssueLocks.ticks_dir(env: ENV.to_h))
        end
      end

      # This machine's per-checkout repository locks (dev#1368), resolved
      # on first use as the tick locks are: the one dir a pass holds its
      # checkout under for each write to the shared `.git` and a starting
      # driver sweeps. Keyed by checkout, not issue — a `LockDir` the
      # `RepositoryLock` of each checkout names its file in.
      #
      # @return [LockDir]
      sig { returns(LockDir) }
      def repository_locks
        @repository_locks ||= HostProbeGuard.probe("the state home (IssueLocks.repos_dir)", inject: "repository_locks:") do
          LockDir.new(dir: IssueLocks.repos_dir(env: ENV.to_h))
        end
      end

      # How a pass waiting on a checkout's repository lock says so: one
      # line naming the lock's path, as a driver waiting on a tick lock
      # does, so the pass's log says what it is waiting for and where.
      #
      # @return [Proc] told the lock's path once before the wait
      sig { returns(LockDir::Waiting) }
      def repository_wait
        ->(path) { @ui.note("{{i}} waiting for another pass's write to the checkout's shared .git — lock #{path}") }
      end

      # How a local driver's pass holds its plan (plans#139): under the
      # machine's tick lock on the plan, told once when another driver of
      # the plan holds it — the wait ends as that driver's pass does, so
      # the two never dispatch inside one another's listing window.
      #
      # @param ui [Dev::Ui] where the wait is told
      # @return [Orchestrator::TickLock]
      sig { params(ui: Dev::Ui).returns(Orchestrator::TickLock) }
      def tick_lock(ui)
        lambda do |plan, pass|
          waiting = lambda do |_path|
            ui.note("{{i}} waiting for another driver of #{plan} on this machine to end its pass — `dev plan watch` lists it")
          end
          tick_locks.hold(plan, waiting:) { pass.call }
        end
      end

      # What a driver does first (dev#1196): the machine's memory of its
      # builds is bounded here, the one moment something already runs
      # for every build. Finished and abandoned records older than the
      # cache TTL go — a running one stays whatever its age — and so does
      # every node, tick and repository lock no process holds; nothing is said,
      # since `dev plan watch` names what the next start removes before
      # it does.
      # The plan files a driver left under `.cursor/plans/` go by the
      # same TTL (plans#137): one whose `read_at` is older and whose body
      # is the issue's as last read — never one an operator edited, nor
      # one a pull or `new` wrote without a driver.
      #
      # @return [void]
      sig { void }
      def sweep_records
        now = Time.now
        build_records.prune(ttl: RECORD_TTL, now:)
        node_locks.prune
        tick_locks.prune
        repository_locks.prune
        @reach_mirror.sweep(ttl: RECORD_TTL, now:)
      end

      # @param dry [Boolean]
      # @return [Orchestrator::Refresh] what the driver does with each
      #   pass's reach: the plan files refreshed from it; nothing under
      #   `dry`, which writes nothing
      sig { params(dry: T::Boolean).returns(Orchestrator::Refresh) }
      def pass_refresh(dry)
        return Orchestrator::DEFAULT_REFRESH if dry

        ->(reach) { @reach_mirror.refresh(reach) }
      end

      # `build --local` and `build --watch` (dev#1213): the driver started
      # as a process of its own — the local one, or the dispatched one —
      # and watched to its end, or to `q`. Its record is named by the id
      # it was dispatched under when something dispatched it, else one
      # minted here, and lands under this accessor's records root, which
      # the driver is told. Under `paused` the driver is the opener's
      # (dev#1227): started with `--paused`, it dispatches nothing until
      # the board's `b`. A local driver with a screen to draw on is
      # started attended (dev#1232): the board's `q` ends it, so it idles
      # at a lull; a driver that prints, or a dispatched one, ends there.
      #
      # @param issue [IssueRef]
      # @param local [Boolean] whether the driver runs the nodes here, else on the pools
      # @param reach [Boolean]
      # @param dry [Boolean]
      # @param jobs [Integer, nil]
      # @param watch [Boolean]
      # @param model [String, nil]
      # @param json [Boolean]
      # @param out [IO, StringIO]
      # @param err [IO, StringIO]
      # @param environment [Hash{String => String, nil}]
      # @param screen [Screen, nil] the terminal the board draws on, nil to print the stream
      # @param paused [Boolean] start the driver paused
      # @return [void]
      # @raise [DriverFailedError] the driver ended without success
      sig do
        params(
          issue: IssueRef, local: T::Boolean, reach: T::Boolean, dry: T::Boolean, jobs: T.nilable(Integer), watch: T::Boolean,
          model: T.nilable(String), json: T::Boolean, out: T.any(IO, StringIO), err: T.any(IO, StringIO),
          environment: T::Hash[String, T.nilable(String)], screen: T.nilable(Screen), paused: T::Boolean,
        ).void
      end
      def watch_driver(issue, local:, reach:, dry:, jobs:, watch:, model:, json:, out:, err:, environment:, screen:, paused: false)
        id = DriverJob.from_environment(environment).dispatch_id || Dispatch.mint_id
        driver = @drivers.spawn(
          argv: driver_argv(issue, id, dispatched: !local, reach:, dry:, jobs:, watch:, model:, paused:, attended: local && !screen.nil?),
          env: ChildDev::SCRUBBED_ENV.merge(BuildRecords::DIR_ENV => build_records.root.to_s),
          dir: build_records.dir(id), chdir: @project_root,
        )
        status = DriverWatcher.new(
          driver: driver, records: build_records, id: id, acts: @board_acts, ui: @ui, out: out, err: err, screen: screen, json: json,
          poll_interval: @poll_interval, sleeper: @sleeper, drivers: @drivers,
        ).run
        return if status.nil? || status.success?

        how = status.signaled? ? "on signal #{status.termsig}" : "with status #{status.exitstatus}"
        raise DriverFailedError, "the driver of #{issue} ended #{how} — its log: #{driver.log_path}"
      end

      # @param json [Boolean]
      # @param dry [Boolean]
      # @return [Screen, nil] the terminal a build's board draws on — none
      #   under `--json` or `--dry`, which print, and none off a terminal
      sig { params(json: T::Boolean, dry: T::Boolean).returns(T.nilable(Screen)) }
      def board_screen(json:, dry:)
        return nil if json || dry

        @screen_factory.call
      end

      # @return [Array<String>] `dev plan drive <ref> --record <id> …`, the flags given carried
      sig do
        params(
          issue: IssueRef, id: String, dispatched: T::Boolean, reach: T::Boolean, dry: T::Boolean, jobs: T.nilable(Integer),
          watch: T::Boolean, model: T.nilable(String), paused: T::Boolean, attended: T::Boolean,
        ).returns(T::Array[String])
      end
      def driver_argv(issue, id, dispatched:, reach:, dry:, jobs:, watch:, model:, paused:, attended:)
        [
          *@dev, "plan", "drive", issue.to_s, "--record", id, *("--dispatched" if dispatched),
          *("--reach" if reach), *("--dry" if dry), *(["--jobs", jobs.to_s] if jobs), *("--watch" if watch),
          *(["--model", model] if model), *("--paused" if paused), *("--attended" if attended),
        ]
      end

      # @return [String] `dev plan build <ref> --local …`, `dev plan build
      #   <ref> --watch …`, `dev plan open <ref> …` or `dev plan open <ref>
      #   --local …`, the verb the driver runs for, its flags spelled back —
      #   what the record says it ran as
      sig do
        params(
          issue: IssueRef, local: T::Boolean, reach: T::Boolean, dry: T::Boolean, jobs: T.nilable(Integer), model: T.nilable(String),
          paused: T::Boolean,
        ).returns(String)
      end
      def build_command(issue, local:, reach:, dry:, jobs:, model:, paused:)
        return ["dev plan open #{issue}", ("--local" if local), ("--reach" if reach)].compact.join(" ") if paused

        [
          "dev plan build #{issue} #{local ? "--local" : "--watch"}",
          ("--reach" if reach),
          ("--dry" if dry),
          ("--jobs #{jobs}" if jobs),
          ("--model #{model}" if model),
        ].compact.join(" ")
      end

      # The log: each event its row through the Ui, wrapped at its width.
      #
      # @param issue [IssueRef] what refs are shortened against
      # @param ui [Dev::Ui]
      # @return [Proc]
      sig { params(issue: IssueRef, ui: Dev::Ui).returns(Orchestrator::Listener) }
      def log_listener(issue, ui)
        ->(event) { event.row(from: issue.owner_repo).lines(ui.width).each { |line| ui.note(line) } }
      end

      # @param ref [String] a ref as typed, or a dispatch id
      # @return [BuildRecord] the newest build of the ref, or the build by id
      # @raise [UsageError] a malformed ref
      # @raise [NoBuildError]
      sig { params(ref: String).returns(BuildRecord) }
      def find_build(ref)
        record = BuildRecords.id?(ref) ? build_records.record(ref) : build_records.newest(parse_ref(ref))
        raise NoBuildError, "no local build of #{ref} on this machine — `dev plan watch` lists them" if record.nil?

        record
      end

      # A sitting at the board over a record, on the terminal, until `q`.
      #
      # @param screen [Screen]
      # @param record [BuildRecord] the driver followed
      # @return [void]
      sig { params(screen: Screen, record: BuildRecord).void }
      def sit_at_board(screen, record)
        view = TerminalBoardView.new(screen: screen)
        presenter = BoardPresenter.new(view: view, record: record, acts: @board_acts, records: build_records, drivers: @drivers)
        BoardSession.new(presenter: presenter, view: view, record: record, ui: @ui, poll_interval: @poll_interval).run
      end

      # Wait for a stopped driver's tally: until it is written, or the
      # driver is gone without one.
      #
      # @param record [BuildRecord]
      # @return [Hash, nil] the tally event; nil when the driver ended without one
      sig { params(record: BuildRecord).returns(T.nilable(T::Hash[String, T.untyped])) }
      def await_tally(record)
        loop do
          # Alive read before the tally: a driver that writes it and exits between the two is still tallied.
          alive = record.alive?
          tally = record.tally
          return tally if tally
          return nil unless alive

          @sleeper.call(@poll_interval)
        end
      end

      # The tally as the log prints it.
      #
      # @param tally [Hash] the tally event
      # @param from [String] "owner/repo" refs are shortened against
      # @return [void]
      sig { params(tally: T::Hash[String, T.untyped], from: String).void }
      def say_tally(tally, from:)
        BuildEvent::Tally.from_h(tally).row(from: from).lines(@ui.width).each { |line| @ui.note(line) }
      end

      # The listing: every record on this machine, newest first.
      #
      # @return [void]
      sig { void }
      def list_builds
        @ui.frame("Builds on this machine") do
          records = build_records.all
          @ui.note("no builds under #{build_records.root} — `dev plan build <ref> --local` or `--watch` leaves one") if records.empty?
          now = Time.now
          records.each { |record| @ui.note(build_row(record, now:)) }
        end
      end

      # One row of the listing: the ref, when it started, where it is —
      # a finished build's tally counts; a running or abandoned one's
      # passes as its run records say them (dev#1179), an abandoned
      # one's last event first, a running one under its flag `paused`
      # (dev#1225) — its id, and its age: how long since its last write,
      # and whether the next driver to start removes it (dev#1196).
      #
      # @param record [BuildRecord]
      # @param now [Time] what the age is measured to
      # @return [String]
      sig { params(record: BuildRecord, now: Time).returns(String) }
      def build_row(record, now:)
        status = record.status
        detail = case status
        when BuildRecord::Status::Finished then tally_counts(T.must(record.tally))
        when BuildRecord::Status::Abandoned
          ["last event #{record.last_event_at.localtime.strftime(LISTING_TIME_FORMAT)}", run_counts(record)].compact.join(" · ")
        else run_counts(record)
        end
        word = status == BuildRecord::Status::Running && record.paused? ? BuildEvent::Paused::PAUSED_WORD : status.serialize
        started = record.driver.started_at.localtime.strftime(LISTING_TIME_FORMAT)
        "#{record.driver.ref}  #{started}  #{word}#{detail ? " (#{detail})" : ""}  — #{record.id}  #{record_age(record, now:)}"
      end

      # @param record [BuildRecord]
      # @param now [Time]
      # @return [String] `8d ago`, since the record's last write; `8d ago — next build removes it` on a stale one
      sig { params(record: BuildRecord, now: Time).returns(String) }
      def record_age(record, now:)
        age = "#{Dev::ElapsedTime.format(now - record.last_write_at)} ago"
        record.stale?(ttl: RECORD_TTL, now:) ? "#{age} — #{NEXT_BUILD_REMOVES}" : age
      end

      # @param record [BuildRecord]
      # @return [String, nil] `running 1 · failed 1`, the build's passes
      #   counted by how each stands, in the order first seen; nil with no run record
      sig { params(record: BuildRecord).returns(T.nilable(String)) }
      def run_counts(record)
        runs = record.runs.sort_by(&:dispatched_at)
        return nil if runs.empty?

        alive = record.alive?
        runs.map { |run| run_word(run, alive) }.tally.map { |word, count| "#{word} #{count}" }.join(" · ")
      end

      # @param run [BuildRecord::RunRecord]
      # @param alive [Boolean] whether the build's driver is alive: an unended pass of a dead one is abandoned
      # @return [String] how the pass stands, in the listing's words
      sig { params(run: BuildRecord::RunRecord, alive: T::Boolean).returns(String) }
      def run_word(run, alive)
        return RUN_OUTCOME_WORDS.fetch(T.must(run.outcome)) if run.completed?

        alive ? RUN_STATUS_WORDS.fetch(run.status) : "abandoned"
      end

      # @param tally [Hash] the tally event
      # @return [String] `built 2 · failed 1`, the states counted, in the tally's order; `nothing` when none
      sig { params(tally: T::Hash[String, T.untyped]).returns(String) }
      def tally_counts(tally)
        counts = BuildEvent::Tally::COUNTED_KEYS.filter_map do |key|
          refs = T.cast(tally.fetch(key, []), T::Array[String])
          "#{key.tr("_", " ")} #{refs.size}" unless refs.empty?
        end
        counts.empty? ? "nothing" : counts.join(" · ")
      end

      # The pass, built on first use: its agent launcher reads the layered
      # settings, which only this verb needs. Its checkout is this one,
      # under the machine's repository lock on this repo (dev#1368).
      #
      # @return [NodePass]
      sig { returns(NodePass) }
      def node_pass
        @node_pass ||= NodePass.new(
          ui: @ui, graph_reader: @graph_reader, store: @store, issues: @issues, pull_requests: @pull_requests,
          provenance: Provenance.new(issues: @issues),
          checkout: NodeCheckout.new(
            git: Dev::Lifecycle::Git.new(root: @project_root),
            repository_lock: RepositoryLock.new(locks: repository_locks, owner_repo: @workspace.origin_repo, waiting: repository_wait),
          ),
          toolchain: WorktreeToolchain.new,
          agent: @agent || Dev::Agent::Accessor.new(settings: @settings),
        )
      end

      # The stage: the plan pulled, its section and drafts read, the
      # proposal asked — or the drafts re-read when every staged entry
      # has one — the result judged by the check, then the drafts written,
      # the section written into the plan and pushed.
      #
      # @param plan_ref [IssueRef] the plan being split
      # @param model [String, nil] `--model`
      # @param err [IO, StringIO] the agent's stream
      # @return [void]
      sig { params(plan_ref: IssueRef, model: T.nilable(String), err: T.any(IO, StringIO)).void }
      def stage_split(plan_ref, model:, err:)
        path = pull_for_split(plan_ref)
        plan = @ui.spin("Reading #{plan_ref} off GitHub") { @store.fetch(plan_ref) }
        root = plan.root
        raise UsageError, "#{root.ref} has no `#{Body::GOAL_HEADING}` to split from — write the plan first" if root.body.goal.empty?

        content = Content.parse(path.read)
        stage = SplitStage.parse(Body.parse(content.body, owner_repo: plan_ref.owner_repo))
        drafts = read_drafts(plan_ref, stage)
        champion = root.body.champion
        staged, rendered, notes =
          if stage&.staged? && stage.entries.all? { |entry| drafts.key?(entry.slug) }
            [restage_from_drafts(stage, drafts), [], ["re-reading the drafts of #{plan_ref}'s `#{Body::SUBTASKS_HEADING}` — no proposal asked"]]
          else
            proposal = propose_split(plan, champion, node_slugs(plan, stage), model:, err:)
            refuse_pending_amends(proposal, root)
            plan, content = grow_target_repos(plan, content, proposal)
            reconcile_split(plan, proposal, stage, drafts)
          end
        drafts = drafts.merge(rendered.to_h { |draft| [draft.slug, draft] })
        validate_stage(staged, drafts, root, champion)
        rehearse_split(plan, staged, drafts, champion)
        rendered.each { |draft| draft.content.write(draft.path) }
        content.with_body(staged.write_into(content.body)).write(path)
        push_file(path, force: false, check: false)
        report_stage(plan_ref, staged, drafts, notes)
      end

      # The plan pulled, so the section is written over the issue's body
      # as it is and pushed through the guard.
      #
      # @param plan_ref [IssueRef]
      # @return [Pathname] the pulled plan file
      sig { params(plan_ref: IssueRef).returns(Pathname) }
      def pull_for_split(plan_ref)
        pull(plan_ref.to_s, merge: false, org: false)
        T.must(find_linked_plan(plan_ref))
      end

      # The plan's drafts, each read in the repo its entry names — the
      # plan's own for a draft no entry names.
      #
      # @param plan_ref [IssueRef]
      # @param stage [SplitStage, nil] the section as read
      # @return [Hash{String => NodeDraft}] by slug
      sig { params(plan_ref: IssueRef, stage: T.nilable(SplitStage)).returns(T::Hash[String, NodeDraft]) }
      def read_drafts(plan_ref, stage)
        repos = (stage&.entries || []).to_h { |entry| [entry.slug, entry.repo] }
        @workspace.split_draft_files(plan_ref).each_with_object({}) do |file, drafts|
          slug = T.must(Content.parse(file.read).draft).slug
          drafts[slug] = NodeDraft.read(file, repo: repos.fetch(slug, plan_ref.owner_repo))
        end
      end

      # Each existing node's slug: the map's, else its title's — a node
      # made before the map, or by hand, is adopted under that name, a
      # second node of the same title under the name and its number.
      #
      # @param plan [Plan]
      # @param stage [SplitStage, nil] the section as read
      # @return [Hash{IssueRef => String}]
      sig { params(plan: Plan, stage: T.nilable(SplitStage)).returns(T::Hash[IssueRef, String]) }
      def node_slugs(plan, stage)
        by_ref = (stage&.map || {}).invert
        plan.nodes.each_with_object({}) do |node, slugs|
          slug = by_ref[node.ref] || Workspace.slugify(node.title)
          slug = "#{slug}-#{node.ref.number}" if slugs.value?(slug)
          slugs[node.ref] = slug
        end
      end

      # The section as the drafts say: each entry's title and Consumes
      # re-read from its file, its other facts kept.
      #
      # @param stage [SplitStage] the staged section
      # @param drafts [Hash{String => NodeDraft}] every entry's draft, by slug
      # @return [SplitStage]
      sig { params(stage: SplitStage, drafts: T::Hash[String, NodeDraft]).returns(SplitStage) }
      def restage_from_drafts(stage, drafts)
        entries = stage.entries.map do |entry|
          drafts.fetch(entry.slug).entry(manual: entry.manual, rewrites: entry.rewrites, rewrites_at: entry.rewrites_at)
        end
        SplitStage.new(state: Body::STAGED_STATE, mappings: stage.mappings, entries: entries)
      end

      # The agent's pass, with one more round when the first answer is not
      # a proposal dev can stage. What the reading finds has an owner
      # (`SplitProposal`): a repair — a field only the agent can supply —
      # goes back into the same session with every repair named and the
      # proposal to fix in place; no proposal at all is asked again from
      # scratch, told what was wrong. What dev adjusted is said and kept.
      #
      # @param slugs [Hash{IssueRef => String}] each existing node's slug
      # @return [SplitProposal]
      # @raise [ProposalRefusedError] after the second round
      sig do
        params(
          plan: Plan, champion: T.nilable(String), slugs: T::Hash[IssueRef, String], model: T.nilable(String), err: T.any(IO, StringIO),
        ).returns(SplitProposal)
      end
      def propose_split(plan, champion, slugs, model:, err:)
        root = plan.root
        repos = root.body.target_repos.empty? ? [root.ref.owner_repo] : root.body.target_repos
        prompt = SplitPrompt.new(plan: plan, repos: repos, champion: champion, slugs: slugs).render
        label = "Proposing the decomposition with the agent"
        resume = T.let(nil, T.nilable(String))
        refusal = T.let(nil, T.nilable(String))
        2.times do
          run = @ui.spin(label) { run_split_agent(prompt, model:, err:, resume:) }
          begin
            proposal = SplitProposal.parse(run.text, default_repo: root.ref.owner_repo, default_org: @settings.default_org)
            proposal.findings.each { |finding| @ui.note(finding.to_s) }
            return proposal
          rescue SplitProposal::RepairError => e
            @ui.note("the proposal needs #{e.findings.size} repair#{"s" unless e.findings.size == 1} — asking the agent, same session:")
            e.findings.each { |finding| @ui.note("  - #{finding}") }
            prompt = SplitRepairPrompt.new(output: run.text, findings: e.findings).render
            label = "Repairing the proposal with the agent"
            resume = run.session_id
            refusal = e.message
          rescue SplitProposal::MalformedError => e
            @ui.note("the proposal was refused: #{e.message}")
            prompt = SplitPrompt.new(plan: plan, repos: repos, champion: champion, slugs: slugs, repair: e.message).render
            label = "Proposing the decomposition again with the agent"
            resume = nil
            refusal = e.message
          end
        end
        raise ProposalRefusedError, "the agent proposed nothing `dev plan split` can read, twice: #{refusal}"
      end

      # @param resume [String, nil] the session to continue, for a repair
      # @return [Dev::Agent::RunResult] the completed run
      # @raise [ProposalRefusedError] when the pass did not complete
      sig { params(prompt: String, model: T.nilable(String), err: T.any(IO, StringIO), resume: T.nilable(String)).returns(Dev::Agent::RunResult) }
      def run_split_agent(prompt, model:, err:, resume: nil)
        run = split_agent.run_prompt(prompt, cwd: @project_root.to_s, model: model, force: true, verb: SPLIT_VERB, out: err, err: err, resume: resume)
        raise ProposalRefusedError, "the agent's pass stopped before it answered" unless run.completed?

        run
      end

      # @return [Dev::Agent::Accessor]
      sig { returns(Dev::Agent::Accessor) }
      def split_agent
        @agent ||= Dev::Agent::Accessor.new(settings: @settings)
      end

      # An amendment the proposal names is pending until the plan's
      # `### Amends` carries an entry naming the same plan and anchor with
      # its done mark.
      #
      # @raise [AmendsPendingError]
      sig { params(proposal: SplitProposal, root: Node).void }
      def refuse_pending_amends(proposal, root)
        done = root.body.amends.select(&:done?).map(&:text)
        pending = proposal.amends.reject do |amendment|
          names = [amendment.plan.to_s, amendment.plan.relative_to(root.ref.owner_repo), "##{amendment.plan.number}"]
          done.any? { |text| text.include?("§ #{amendment.anchor}") && names.any? { |name| text.include?(name) } }
        end
        return if pending.empty?

        lines = pending.map { |amendment| "  - #{amendment}" }
        raise AmendsPendingError,
          "the decomposition needs another plan to say something different — a node never edits a plan body. " \
            "Make each edit through `dev plan pull`/`push`, add it under `#{Body::AMENDS_HEADING}` of #{root.ref} " \
            "as `<plan> § <anchor> — <what changed> (done <date>)`, then split again:\n#{lines.join("\n")}"
      end

      # The plan's `Target repos:` grown to the repos the proposal's nodes
      # reach: the adopter set a Rollout says is computed at split time is
      # the proposal's to compute and dev's to write (the rollout-partition
      # rule — the line follows the query, never a list the plan
      # remembers). The line is written into the plan the check reads and
      # the file the stage pushes; a plan without the line, or one the
      # proposal stays within, is left as it stands.
      #
      # @return [Array(Plan, Content)] the plan and the pulled file's content, the line grown
      sig { params(plan: Plan, content: Content, proposal: SplitProposal).returns([Plan, Content]) }
      def grow_target_repos(plan, content, proposal)
        root = plan.root
        declared = root.body.target_repos
        added = proposal.target_repos - declared
        return [plan, content] if declared.empty? || added.empty?

        repos = declared + added
        @ui.note("`Target repos:` gains #{added.join(", ")} — the split's nodes reach #{added.size == 1 ? "it" : "them"}")
        grown = Plan.new(root: root.with_body(root.body.with_target_repos(repos).text), nodes: plan.nodes)
        body = Body.parse(content.body, owner_repo: root.ref.owner_repo).with_target_repos(repos).text
        [grown, content.with_body(body)]
      end

      # Match the proposal to the plan's nodes by slug against the map: a
      # slug with a draft already is the draft's (the file is the spec;
      # no proposal is re-generated for it); a slug no node has is new; a
      # node's is kept as it stands (closed, with a PR, or resting on
      # anchors the plan still has) or rewritten (open, no PR, an anchor
      # gone). A kept node that is open without a PR, whose entry names
      # Consumes its body lacks, is staged too — its own body with the
      # entries added — so the edges they ride are made; one closed or
      # with a PR is left as it is and the report says what it did not
      # gain. A node the proposal leaves out stays in the map.
      #
      # @param stage [SplitStage, nil] the section as read
      # @param drafts [Hash{String => NodeDraft}] the drafts on disk, by slug
      # @return [Array(SplitStage, Array<NodeDraft>, Array<String>)] the staged section, the drafts to render, the notes
      sig do
        params(plan: Plan, proposal: SplitProposal, stage: T.nilable(SplitStage), drafts: T::Hash[String, NodeDraft])
          .returns([SplitStage, T::Array[NodeDraft], T::Array[String]])
      end
      def reconcile_split(plan, proposal, stage, drafts)
        slugs = node_slugs(plan, stage)
        existing_of = proposal.entries.to_h { |entry| [entry.slug, plan.nodes.find { |node| slugs.fetch(node.ref) == entry.slug }] }
        map = existing_of.compact.transform_values(&:ref)
        anchors = plan.root.body.heading_anchors
        mappings = T.let([], T::Array[SplitStage::Mapping])
        entries = T.let([], T::Array[SplitStage::Entry])
        rendered = T.let([], T::Array[NodeDraft])
        notes = T.let([], T::Array[String])
        proposal.entries.each do |entry|
          existing = existing_of[entry.slug]
          path = @workspace.draft_path(plan.ref.owner_repo, plan.ref.number, entry.slug)
          if (draft = drafts[entry.slug])
            previous = stage&.entries&.find { |candidate| candidate.slug == entry.slug }
            entries << draft.entry(
              manual: previous ? previous.manual : entry.manual,
              rewrites: previous ? previous.rewrites : existing&.ref, rewrites_at: previous ? previous.rewrites_at : existing&.updated_at,
            )
          elsif existing.nil?
            draft = NodeDraft.compose(entry:, proposal:, parent: plan.ref, parent_title: plan.root.title, map:, path:)
            rendered << draft
            entries << draft.entry(manual: entry.manual)
          elsif !existing.open? || existing.pull_request || existing.body.anchors_linking(plan.ref).all? { |anchor| anchors.include?(anchor) }
            missing = missing_consumes(entry, existing)
            names = missing.map { |consumption| "`#{consumption.name}`" }.join(", ")
            if existing.open? && existing.pull_request.nil? && !missing.empty?
              draft = NodeDraft.keep(entry:, proposal:, node: existing, consumes: missing, parent: plan.ref, map:, path:)
              rendered << draft
              entries << draft.entry(manual: entry.manual, rewrites: existing.ref, rewrites_at: T.must(existing.updated_at))
              notes << "kept #{existing.ref} — #{existing.title} — Consumes gains #{names}: #{path}"
            else
              mappings << SplitStage::Mapping.new(slug: entry.slug, ref: existing.ref, title: existing.title)
              why = existing.open? ? "it has a PR" : "it is closed"
              notes << (missing.empty? ? "kept #{existing.ref} — #{existing.title}" : "kept #{existing.ref} — #{existing.title} — the proposal adds Consumes #{names}, not applied: #{why}")
            end
          else
            draft = NodeDraft.compose(entry:, proposal:, parent: plan.ref, parent_title: plan.root.title, map:, path:)
            rendered << draft
            entries << draft.entry(manual: entry.manual, rewrites: existing.ref, rewrites_at: T.must(existing.updated_at))
          end
        end
        proposed = proposal.entries.map(&:slug)
        plan.nodes.reject { |node| proposed.include?(slugs.fetch(node.ref)) }.each do |node|
          mappings << SplitStage::Mapping.new(slug: slugs.fetch(node.ref), ref: node.ref, title: node.title)
          notes << "#{node.ref} — #{node.title} is not in the proposal; close it by hand if it is stale"
        end
        [SplitStage.new(state: Body::STAGED_STATE, mappings: mappings, entries: entries), rendered, notes]
      end

      # @param entry [SplitProposal::Entry] the node as proposed
      # @param node [Node] the node as it stands
      # @return [Array<SplitProposal::Consumption>] the entry's Consumes the node's body lacks, by name
      sig { params(entry: SplitProposal::Entry, node: Node).returns(T::Array[SplitProposal::Consumption]) }
      def missing_consumes(entry, node)
        names = node.body.consumes.map(&:name)
        entry.consumes.reject { |consumption| names.include?(consumption.name) }
      end

      # What no stage may carry: a node that reads as a plan edit, a
      # manual node under a plan with no champion, an entry waiting on a
      # slug the section lacks or on itself around a cycle.
      #
      # @param stage [SplitStage] the staged section
      # @param drafts [Hash{String => NodeDraft}] every entry's draft, by slug
      # @raise [PlanEditNodeError, NoChampionError, SplitStage::UnresolvedSiblingError, SplitStage::CycleError]
      sig { params(stage: SplitStage, drafts: T::Hash[String, NodeDraft], root: Node, champion: T.nilable(String)).void }
      def validate_stage(stage, drafts, root, champion)
        stage.entries.each do |entry|
          draft = drafts.fetch(entry.slug)
          if Body.parse(draft.body, owner_repo: entry.repo).reads_as_plan_edit?
            raise PlanEditNodeError, "#{entry.slug} (#{draft.path}) reads as editing a plan body — a spec edit is an `#{Body::AMENDS_HEADING}` entry, not a node"
          end
          raise NoChampionError, "#{entry.slug} is manual and #{root.ref} names no `Champion:` to assign it to" if entry.manual && champion.nil?
        end
        stage.order
      end

      # `graph --check` over the plan as the stage would leave it.
      #
      # @raise [ChecksFailedError]
      sig { params(plan: Plan, stage: SplitStage, drafts: T::Hash[String, NodeDraft], champion: T.nilable(String)).void }
      def rehearse_split(plan, stage, drafts, champion)
        findings = @ui.spin("Checking the staged plan") { @split_rehearsal.call(plan:, stage:, drafts:, champion:) }
        findings.each { |finding| @ui.note(finding.text) }
        failures = findings.count(&:failure)
        return if failures.zero?

        raise ChecksFailedError, "#{plan.ref}: the proposal fails #{failures} check#{"s" unless failures == 1} — nothing staged"
      end

      # @param notes [Array<String>] what the reconciliation decided of the existing nodes
      # @return [void]
      sig { params(plan_ref: IssueRef, stage: SplitStage, drafts: T::Hash[String, NodeDraft], notes: T::Array[String]).void }
      def report_stage(plan_ref, stage, drafts, notes)
        notes.each { |note| @ui.note(note) }
        stage.entries.each do |entry|
          verb = entry.rewrites ? "rewrite #{entry.rewrites}" : "create"
          @ui.note("#{verb} — #{entry.title}#{" (manual)" if entry.manual}: #{drafts.fetch(entry.slug).path}")
        end
        count = stage.entries.size
        @ui.note(
          "{{v}} staged #{count} node#{"s" unless count == 1} in #{plan_ref}'s `#{Body::SUBTASKS_HEADING}` — " \
            "edit the drafts, then `dev plan split #{plan_ref} --apply`",
        )
      end

      # The apply: the plan pulled, its staged section and drafts read,
      # the plan held unless it is or `plan.split_hold` says not to, the
      # entries created and rewritten blockers first, the tokens that
      # named a sibling created later resolved, each draft linked to its
      # issue, the section rewritten as the map and pushed, the native
      # sub-issue list put in topological order, what stands checked.
      #
      # @param plan_ref [IssueRef]
      # @raise [UsageError, NoChampionError, HoldError, StaleStageError, PlacementError, ChecksFailedError]
      # @raise [Dev::Settings::InvalidSettingError] a `plan.split_hold` that is neither `true` nor `false`
      sig { params(plan_ref: IssueRef).void }
      def apply_split(plan_ref)
        # Read before anything is written: a refused value stops the verb whole.
        split_hold = @settings.plan_split_hold
        path = pull_for_split(plan_ref)
        content = Content.parse(path.read)
        stage = SplitStage.parse(Body.parse(content.body, owner_repo: plan_ref.owner_repo))
        raise UsageError, "#{plan_ref} has no staged `#{Body::SUBTASKS_HEADING}` — `dev plan split #{plan_ref}` stages one" unless stage&.staged?

        plan = @ui.spin("Reading #{plan_ref} off GitHub") { @store.fetch(plan_ref) }
        drafts = read_drafts(plan_ref, stage)
        missing = stage.entries.map(&:slug) - drafts.keys
        raise UsageError, "#{plan_ref}'s `#{Body::SUBTASKS_HEADING}` stages #{missing.join(", ")} with no draft file — `dev plan split #{plan_ref}` renders it" unless missing.empty?

        stage = restage_from_drafts(stage, drafts)
        champion = plan.root.body.champion
        manual = stage.entries.find(&:manual)
        raise NoChampionError, "#{manual.slug} is manual and #{plan_ref} names no `Champion:` to assign it to" if manual && champion.nil?

        hold_for_split(plan_ref) if split_hold && !stage.entries.empty?
        refs = stage.map
        pending = T.let([], T::Array[[NodeDraft, Issues::Issue]])
        stage.order.each do |entry|
          draft = drafts.fetch(entry.slug)
          issue = entry.rewrites ? rewrite_node(plan, entry, draft, refs) : create_node(plan, entry, draft, refs, champion)
          refs[entry.slug] = IssueRef.new(owner_repo: entry.repo, number: issue.number)
          pending << [draft, issue] unless draft.resolvable?(refs)
        end
        pending.each { |draft, issue| resolve_tokens(draft, issue, refs) }
        content.with_body(stage.applied(refs).write_into(content.body)).write(path)
        push_file(path, force: false, check: false)
        order_sub_issues(plan_ref)
        check_applied(plan_ref)
      end

      # The gate the apply's nodes sit behind (plans#137, *`--apply`
      # holds the plan it adds nodes to*; plans#139, *`held` stays the
      # split's gate*): a plan is born unheld (`place`), so no split —
      # first or re-run — finds a gate already there, and a driver ticking
      # on an assigned plan would dispatch a node the moment it exists, a
      # spec nobody has read. So a plan whose root lacks `held` is held
      # before the first node is created, and the apply says so; `build
      # <ref>` lifts it. A held plan is left as it stands, and nothing is
      # said of it. The nodes carry no hold of their own.
      #
      # @param plan_ref [IssueRef]
      # @return [void]
      # @raise [HoldError] the label did not read back, or the store refused it
      sig { params(plan_ref: IssueRef).void }
      def hold_for_split(plan_ref)
        acted = acted(@ui.spin("Putting `#{Node::HELD_LABEL}` on #{plan_ref}") { @board_acts.hold(plan_ref) })
        @ui.note("#{acted.line} — its new nodes wait for review; build #{plan_ref} lifts it") if acted.written
      end

      # @return [Issues::Issue] the created issue
      sig do
        params(plan: Plan, entry: SplitStage::Entry, draft: NodeDraft, refs: T::Hash[String, IssueRef], champion: T.nilable(String))
          .returns(Issues::Issue)
      end
      def create_node(plan, entry, draft, refs, champion)
        body = draft.issue_body(refs, pending: true)
        issue = @ui.spin("Creating \"#{entry.title}\" at #{entry.repo}") do
          @issues.create(entry.repo, title: entry.title, body: Dev::Plan.to_issue_body(body))
        end
        ref = IssueRef.new(owner_repo: entry.repo, number: issue.number)
        link_draft(draft, entry.repo, issue, body)
        placed = place(entry.repo, issue, Placement.new(parent: plan.ref, blocked_by: draft.blocked_by(refs)))
        placed << mark_manual(ref, T.must(champion)) if entry.manual
        @ui.note("{{v}} created #{ref} — #{entry.title} (#{issue.html_url})#{placed}")
        issue
      end

      # The draft linked to its issue: the body written as a linked plan
      # at the issue's conventional path (or the linked plan the node
      # already has), the draft file gone.
      #
      # @param draft [NodeDraft]
      # @param owner_repo [String] the issue's repo
      # @param issue [Issues::Issue] as created or updated
      # @param body [String] the body as written to the issue
      # @param path [Pathname, nil] the node's linked plan, when it has one
      # @return [void]
      sig { params(draft: NodeDraft, owner_repo: String, issue: Issues::Issue, body: String, path: T.nilable(Pathname)).void }
      def link_draft(draft, owner_repo, issue, body, path: nil)
        linked = write_linked_plan(owner_repo, issue, body, path: path)
        FileUtils.rm_f(draft.path) unless draft.path.expand_path == linked.expand_path
      end

      # @return [String] what the result line says of the marks
      # @raise [PlacementError]
      sig { params(ref: IssueRef, champion: String).returns(String) }
      def mark_manual(ref, champion)
        @ui.spin("Labelling it `#{Node::MANUAL_LABEL}`") { @issues.add_labels(ref, [Node::MANUAL_LABEL]) }
        @ui.spin("Assigning it to @#{champion}") { @issues.assign(ref, champion) }
        " — manual, assigned to @#{champion}"
      rescue Issues::Error => e
        raise PlacementError, "#{ref} is created and linked, but marking it manual failed: #{e.message}"
      end

      # A rewrite's Consumes ride edges like a creation's: the edges the
      # draft derives and the node lacks are added, the ones it has are
      # kept (an edge no Consumes rides is the check's to name, not this
      # verb's to drop). A kept node grown by Consumes entries takes the
      # same path: its draft is the node's own body with the entries
      # added. A title the draft changed renames the issue.
      #
      # @return [Issues::Issue] the rewritten issue
      # @raise [StaleStageError, PlacementError]
      sig { params(plan: Plan, entry: SplitStage::Entry, draft: NodeDraft, refs: T::Hash[String, IssueRef]).returns(Issues::Issue) }
      def rewrite_node(plan, entry, draft, refs)
        node = T.must(entry.rewrites)
        issue = @ui.spin("Fetching #{node}") { @issues.get(node.owner_repo, node.number) }
        if issue.updated_at != entry.rewrites_at
          raise StaleStageError, "#{node} changed since the stage was written (#{entry.rewrites_at}) — run `dev plan split #{plan.ref}` again"
        end

        body = draft.issue_body(refs, pending: true)
        updated = @ui.spin("Rewriting #{node}") do
          @issues.update(node.owner_repo, node.number, body: Dev::Plan.to_issue_body(body), title: (entry.title if entry.title != issue.title))
        end
        link_draft(draft, node.owner_repo, updated, body, path: find_linked_plan(node))
        had = plan.nodes.find { |candidate| candidate.ref == node }&.blocked_by || []
        placed = place(node.owner_repo, updated, Placement.new(parent: nil, blocked_by: draft.blocked_by(refs) - had))
        @ui.note("{{v}} rewrote #{node} — #{entry.title}#{placed}")
        updated
      end

      # A body created while a sibling it names had no number yet: written
      # again with every token resolved.
      sig { params(draft: NodeDraft, issue: Issues::Issue, refs: T::Hash[String, IssueRef]).void }
      def resolve_tokens(draft, issue, refs)
        body = draft.issue_body(refs)
        updated = @ui.spin("Resolving the sibling refs in #{draft.repo}##{issue.number}") do
          @issues.update(draft.repo, issue.number, body: Dev::Plan.to_issue_body(body))
        end
        write_linked_plan(draft.repo, updated, body, path: find_linked_plan(IssueRef.new(owner_repo: draft.repo, number: issue.number)))
      end

      # The plan read back, its nodes ordered by depth then title, the
      # native list told so.
      sig { params(plan_ref: IssueRef).void }
      def order_sub_issues(plan_ref)
        plan = @ui.spin("Reading #{plan_ref} back") { @store.fetch(plan_ref) }
        order = Topology.new(nodes: plan.nodes, edges: plan.edges).order
        @ui.spin("Ordering #{plan_ref}'s sub-issues as the graph reads") { @issues.reorder_sub_issues(plan_ref, order) }
        @ui.note("{{v}} #{plan_ref} lists #{order.size} node#{"s" unless order.size == 1}: #{order.join(", ")}")
      end

      # @raise [ChecksFailedError]
      sig { params(plan_ref: IssueRef).void }
      def check_applied(plan_ref)
        checks = @ui.spin("Checking #{plan_ref}") { Checks.new(reach: @graph_reader.reach(plan_ref)).call }
        checks.each { |check| @ui.note(check.to_s) }
        failures = checks.count(&:failure?)
        return if failures.zero?

        raise ChecksFailedError, "#{plan_ref}: #{failures} check failure#{"s" unless failures == 1} after the split — fix the nodes by hand"
      end

      # The one reading of a ref typed at a verb: a bare number is this
      # repo's — the org plans repo's under `org`, the sugar `--org` keeps —
      # and every other form names its own repo.
      #
      # @param text [String] an issue ref as typed
      # @param org [Boolean] a bare number is the org plans repo's
      # @return [IssueRef]
      # @raise [UsageError]
      sig { params(text: String, org: T::Boolean).returns(IssueRef) }
      def parse_ref(text, org: false)
        IssueRef.parse(text, default_repo: target_repo(org:), default_org: @settings.default_org)
      rescue IssueRef::MalformedError => e
        raise UsageError, e.message
      end

      # What the graph stands on: the issue as typed, or nil for the org's.
      #
      # @param ref [String, nil] as typed
      # @param org [Boolean]
      # @return [IssueRef, nil]
      # @raise [UsageError] a malformed ref, a ref with `org`, or neither
      sig { params(ref: T.nilable(String), org: T::Boolean).returns(T.nilable(IssueRef)) }
      def graph_subject(ref, org:)
        if org
          raise UsageError, "`dev plan graph --org` takes no ref — the org's open plans are its roots" if ref

          return nil
        end
        raise UsageError, "usage: dev plan graph <ref> … (or --org)" if ref.nil?

        parse_ref(ref)
      end

      # Read, derive and check: the snapshot of an issue's reach or of the
      # org's open plans. The runs derived over are this machine's: the
      # newest run record of every node but the root in any local build
      # dir (dev#1179), so a `--local` pass that failed reads `failed`
      # here as it does on the board that ran it; a run on GitHub is the
      # dispatched executor's and is not read.
      #
      # @param issue [IssueRef, nil] nil for the org's
      # @param reach [Boolean] show the reach; the subtree alone otherwise
      # @param check [Boolean] apply the validity rules
      # @param deep [Boolean] show every sub-plan's nodes
      # @param abandoned [Proc] told each node whose newest local record was abandoned, with the build that left it
      # @return [Snapshot]
      # @raise [BuildRecord::MalformedRunError] a run record on this machine of another shape
      sig do
        params(
          issue: T.nilable(IssueRef), reach: T::Boolean, check: T::Boolean, deep: T::Boolean,
          abandoned: T.proc.params(ref: IssueRef, record: BuildRecord).void,
        ).returns(Snapshot)
      end
      def graph_snapshot(issue, reach:, check:, deep:, abandoned:)
        # The reader narrows what is shown, never what is read: the subtree
        # view is the same graph with its externals unshown.
        graph = issue ? @graph_reader.reach(issue, subtree: !reach, deep:) : @graph_reader.org(@settings.plans_repo, deep:)
        # The leaves alone: a plan has no run, so none is asked for (plans#139).
        runs = build_records.latest_runs(graph.leaves, &abandoned)
        derived = Derivation.new(reach: graph, runs: runs).call
        checks = check ? Checks.new(reach: graph).call : []
        Snapshot.new(reach: graph, derived: derived, checks: checks, runs: runs)
      end

      # @param issue [IssueRef, nil]
      # @param reach [Boolean]
      # @return [String] the frame's title
      sig { params(issue: T.nilable(IssueRef), reach: T::Boolean).returns(String) }
      def graph_title(issue, reach:)
        return "Graph of #{@settings.plans_repo}'s open plans" if issue.nil?

        "Graph of #{issue} (#{selection_name(reach)})"
      end

      # @param reach [Boolean]
      # @return [String] what a frame calls the selection in effect
      sig { params(reach: T::Boolean).returns(String) }
      def selection_name(reach)
        reach ? "the reach" : "the subtree"
      end

      # @param issue [IssueRef, nil]
      # @return [String] the spin's name
      sig { params(issue: T.nilable(IssueRef)).returns(String) }
      def graph_reading(issue)
        return "Reading #{@settings.plans_repo}'s open plans off GitHub" if issue.nil?

        "Reading #{issue}'s reach off GitHub"
      end

      # @param path [Pathname] a linked plan file
      # @return [String] its state, issue and path as one aligned line
      sig { params(path: Pathname).returns(String) }
      def status_line(path)
        plan = Content.parse(path.read)
        header = T.must(plan.header)
        issue = @ui.spin("Fetching #{header.issue_ref}") { @issues.get(header.owner_repo, header.number) }
        state = sync_state(header, plan.body, Dev::Plan.from_issue_body(issue.body))
        "#{state.ljust(10)} #{header.issue_ref.ljust(30)} #{path}"
      end

      # PATCH the issue with the plan's body, renaming it when the H1 moved.
      #
      # @param header [Dev::Plan::Header]
      # @param plan [Dev::Plan::Content]
      # @param issue [Dev::Plan::Issues::Issue] as fetched before the push
      # @return [Dev::Plan::Issues::Issue] the updated issue
      sig { params(header: Header, plan: Content, issue: Issues::Issue).returns(Issues::Issue) }
      def update_issue(header, plan, issue)
        title = extract_title(plan.body)
        @issues.update(
          header.owner_repo, header.number,
          body: Dev::Plan.to_issue_body(plan.body),
          title: (title if title && title != issue.title),
        )
      end

      # The drift report: which nodes the edit reaches, and the refusal.
      # Nothing is read off GitHub unless an anchored section changed;
      # a leaf plan, or an edit no open node links, reports nothing.
      #
      # @param header [Dev::Plan::Header]
      # @param before [String] the body on GitHub — the one the nodes were written against
      # @param after [String] the body being pushed
      # @param force [Boolean] push under an affected node's pass
      # @return [void]
      # @raise [AffectedNodeInFlightError]
      sig { params(header: Header, before: String, after: String, force: T::Boolean).void }
      def report_drift(header, before:, after:, force:)
        ref = IssueRef.new(owner_repo: header.owner_repo, number: header.number)
        drift = Drift.new(
          before: Body.parse(before, owner_repo: header.owner_repo),
          after: Body.parse(after, owner_repo: header.owner_repo),
        )
        return if drift.changed_anchors.empty?

        reach = @ui.spin(graph_reading(ref)) { @graph_reader.reach(ref) }
        plan = reach.plans[ref]
        return if plan.nil? || plan.leaf?

        affected = drift.affected(plan)
        return if affected.empty?

        runs = @ui.spin("Reading the affected nodes' runs off GitHub") { @runs.latest(affected.map { |each| each.node.ref }) }
        derived = Derivation.new(reach: reach, runs: runs).call
        affected.each do |each|
          state = derived.fetch(each.node.ref).state.serialize
          @ui.note("{{i}} #{each.node.ref.relative_to(ref.owner_repo)} (#{state}) links #{each.anchors.map { |anchor| "##{anchor}" }.join(", ")} — changed by this push")
        end
        @ui.note("{{i}} re-run `dev plan split #{ref}` to bring the affected nodes' specs along.")

        in_flight = affected.select { |each| derived.fetch(each.node.ref).state.in_flight? }
        return if in_flight.empty?

        names = in_flight.map { |each| each.node.ref.relative_to(ref.owner_repo) }.join(", ")
        if plan.root.held?
          @ui.note("{{i}} #{ref} is held; pushing over #{names}.")
        elsif force
          @ui.note("{{!}} #{names} built against the previous body (the PR's `parent-synced-at` stamp names it).")
        else
          raise AffectedNodeInFlightError,
            "#{names} #{in_flight.size == 1 ? "is" : "are"} dispatched or running against the previous body — " \
            "wait for the pass, or push with --force."
        end
      end

      sig { params(header: Header, local_body: String, remote_body: String).returns(String) }
      def sync_state(header, local_body, remote_body)
        base = @merge_base.read(header.owner_repo, header.number, synced_at: header.synced_at)
        return "unknown" if base.nil?

        local_dirty = local_body != base
        remote_dirty = remote_body != base
        if local_dirty && remote_dirty then "diverged"
        elsif local_dirty then "ahead"
        elsif remote_dirty then "behind"
        else "clean"
        end
      end

      # Apply a placement to an issue that exists and is linked: one write per
      # fact, each spun. Returns the suffix the confirmation line carries
      # (" — sub-issue of X — blocked by Y, Z"), empty when nothing was
      # placed. No label is written: a plan is born unheld (plans#139, *no
      # hold at creation*; dev#1297) — an unassigned plan is not driven,
      # so a hold at creation protected against nothing and cost every
      # new plan a `resume`. `held` stays the owner's pause (`dev plan
      # hold`) and the split's review gate (`hold_for_split`).
      #
      # @param owner_repo [String] the issue's "owner/repo"
      # @param issue [Dev::Plan::Issues::Issue]
      # @param placement [Placement]
      # @return [String]
      # @raise [PlacementError] when a write is refused, naming the issue and the write
      sig { params(owner_repo: String, issue: Issues::Issue, placement: Placement).returns(String) }
      def place(owner_repo, issue, placement)
        ref = IssueRef.new(owner_repo: owner_repo, number: issue.number)
        suffix = +""
        if (parent = placement.parent)
          @ui.spin("Adding it under #{parent}") { @issues.add_sub_issue(parent, sub_issue_id: issue_id(issue, ref)) }
          suffix << " — sub-issue of #{parent}"
        end
        placement.blocked_by.each do |blocker|
          @ui.spin("Blocking it on #{blocker}") { @issues.add_blocked_by(ref, blocker) }
        end
        suffix << " — blocked by #{placement.blocked_by.join(", ")}" unless placement.blocked_by.empty?
        suffix
      rescue Issues::Error => e
        raise PlacementError, "#{ref} is created and linked, but placing it failed: #{e.message}"
      end

      # @param issue [Dev::Plan::Issues::Issue]
      # @param ref [Dev::Plan::IssueRef] the same issue, for the message
      # @return [Integer] the issue's numeric id
      # @raise [Dev::Plan::Issues::Error] when the response carried none
      sig { params(issue: Issues::Issue, ref: IssueRef).returns(Integer) }
      def issue_id(issue, ref)
        issue.id || raise(Issues::Error, "unexpected gh api response: #{ref} has no id")
      end

      # The repo a verb acts in: this checkout's, the configured org plans
      # repo under `org`, or the one `repo` names — `owner/repo` as given,
      # or a bare `repo` under the owner `repo#n` expands under. `org` is
      # `--repo <plans repo>` spelled short, so the two together are one
      # choice made twice and refused.
      #
      # @param org [Boolean] the org plans repo
      # @param repo [String, nil] a repo as typed
      # @return [String] "owner/repo"
      # @raise [UsageError] a malformed repo, or `org` beside `repo`
      sig { params(org: T::Boolean, repo: T.nilable(String)).returns(String) }
      def target_repo(org:, repo: nil)
        raise UsageError, "--org and --repo are one choice — --org is --repo <the org plans repo>; give one" if org && repo
        return @settings.plans_repo if org
        return @workspace.origin_repo if repo.nil?

        IssueRef.parse_repo(repo, default_repo: @workspace.origin_repo, default_org: @settings.default_org)
      rescue IssueRef::MalformedError => e
        raise UsageError, e.message
      end

      # Write the plan file (header + optional Cursor local layers + markdown
      # body + optional sub-issues render) and refresh the merge base — the
      # single definition of "synced". The merge base stores the markdown
      # body only.
      #
      # @param owner_repo [String]
      # @param issue [Dev::Plan::Issues::Issue]
      # @param body [String] markdown body
      # @param path [Pathname, nil]
      # @param frontmatter [String, nil] Cursor YAML block to preserve locally
      # @param session_comment [String, nil] Cursor session comment to preserve locally
      # @param sub_issues [String, nil] the sub-issues render, as pulled
      # @param facts [NodeFacts, nil] what the store read of the issue, for
      #   the header's `store:` block; nil from a verb that did not read the store
      # @return [Pathname] the written path
      sig do
        params(
          owner_repo: String,
          issue: Issues::Issue,
          body: String,
          path: T.nilable(Pathname),
          frontmatter: T.nilable(String),
          session_comment: T.nilable(String),
          sub_issues: T.nilable(String),
          facts: T.nilable(NodeFacts),
        ).returns(Pathname)
      end
      def write_linked_plan(owner_repo, issue, body, path: nil, frontmatter: nil, session_comment: nil, sub_issues: nil, facts: nil)
        path ||= @workspace.plan_path(owner_repo, issue.number, issue.title)
        header = Header.new(owner_repo: owner_repo, number: issue.number, synced_at: issue.updated_at, store: facts)
        content = Content.new(
          header: header, session_comment: session_comment, frontmatter: frontmatter, body: body, sub_issues: sub_issues,
        )
        content.write(path)
        @merge_base.write(owner_repo, issue.number, body, synced_at: issue.updated_at)
        path
      end

      # The base is the body as the issue reads it back — trailing blank
      # lines dropped, one newline at the end — since that is what the
      # next push's fetch compares against; a local body that ends in
      # blank lines is otherwise its own "remote change".
      #
      # @param path [Pathname]
      # @param plan [Dev::Plan::Content]
      # @param issue [Dev::Plan::Issues::Issue]
      sig { params(path: Pathname, plan: Content, issue: Issues::Issue).void }
      def record_sync(path, plan, issue)
        header = T.must(plan.header)
        plan.with_synced_at(issue.updated_at).write(path)
        @merge_base.write(header.owner_repo, header.number, Dev::Plan.from_issue_body(Dev::Plan.to_issue_body(plan.body)), synced_at: issue.updated_at)
      end

      # Move a freshly linked file to the `gh-<n>-<slug>.plan.md` convention
      # inside the workspace plans dir (no-op when it's already there).
      #
      # @return [Pathname] the conventional path
      sig { params(path: Pathname, owner_repo: String, issue: Issues::Issue).returns(Pathname) }
      def move_into_convention(path, owner_repo, issue)
        target = @workspace.plan_path(owner_repo, issue.number, issue.title)
        return path if path.expand_path == target.expand_path

        FileUtils.mkdir_p(target.dirname)
        FileUtils.mv(path, target)
        target
      end

      # @param body [String]
      # @return [String, nil] the first H1 heading, which doubles as the title
      sig { params(body: String).returns(T.nilable(String)) }
      def extract_title(body)
        body[/^# (.+)$/, 1]&.strip
      end

      # Resolve push's optional argument: nothing (the sole linked plan), an
      # issue ref (the linked plan of that repo and number, like pull), or a
      # file path. The hint names the full ref: the bare number alone is
      # this repo's, and the plan not found may be another's.
      #
      # @param target [String, nil]
      # @param org [Boolean] a bare number is the org plans repo's
      # @return [Pathname]
      # @raise [UsageError] a malformed ref, or one with no linked plan here
      sig { params(target: T.nilable(String), org: T::Boolean).returns(Pathname) }
      def push_path(target, org:)
        return sole_linked_plan if target.nil?
        return Pathname.new(target) unless IssueRef.ref?(target)

        ref = parse_ref(target, org:)
        find_linked_plan(ref) || raise(UsageError, "no linked plan for #{ref} — run `dev plan pull #{ref}` first.")
      end

      # @param ref [IssueRef]
      # @return [Pathname, nil] the workspace's plan file linked to the issue
      sig { params(ref: IssueRef).returns(T.nilable(Pathname)) }
      def find_linked_plan(ref)
        @workspace.linked_plan_files.find do |path|
          header = T.must(Content.parse(path.read).header)
          header.owner_repo == ref.owner_repo && header.number == ref.number
        end
      end

      sig { returns(Pathname) }
      def sole_linked_plan
        files = @workspace.linked_plan_files
        raise UsageError, "no linked plans in #{@workspace.plans_dir} — link one first." if files.empty?
        return files.fetch(0) if files.size == 1

        raise UsageError, "multiple linked plans — specify one: dev plan push <file>\n  #{files.join("\n  ")}"
      end

      sig { returns(Pathname) }
      def sole_unlinked_plan
        files =
          if @workspace.plans_dir.directory?
            @workspace.plans_dir.glob(Workspace::PLAN_GLOB).sort.reject do |path|
              Content.parse(path.read).header
            end
          else
            []
          end
        return files.fetch(0) if files.size == 1

        raise UsageError, "specify the plan file: dev plan link <ref> <file>"
      end
    end
  end
end

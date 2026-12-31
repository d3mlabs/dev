# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "time"
require "tmpdir"
require_relative "gh"
require_relative "snapshot_branch"
require_relative "workflow_run"

module Dev
  module Lifecycle
    # The forge's side of a `workflow_dispatch`, over gh: dispatch a
    # workflow on a ref with inputs, find the run that dispatch made, watch
    # it to its end, bring an artifact of it back. The dispatch endpoint
    # returns no run id, so the run is found by what exists for this
    # dispatch alone: its snapshot branch (the lifecycle lane, `locate`) or
    # the name the workflow computed from the inputs (the plan lane,
    # `locate_by_name`). The listing lags the dispatch by seconds, so both
    # poll, bounded. Every call runs in the checkout's repo unless `repo:`
    # names another — a plan's node repo, which this checkout need not be.
    class WorkflowRuns
      extend T::Sig

      # The dispatch was accepted and no run of it was listed within the wait.
      class RunNotListedError < RuntimeError; end

      # What the forge says of a workflow a repo does not carry, or one
      # this identity cannot see: the same answer for both.
      NOT_FOUND = "HTTP 404"

      # The watch broke before the run ended (a lost connection, gh
      # killed); the run itself continues on the forge.
      class WatchLostError < RuntimeError; end

      # gh answered with something that is not a run.
      class MalformedRunError < RuntimeError; end

      # What `gh run list`/`gh run view --json` are asked for.
      FIELDS = "databaseId,url,status,conclusion,createdAt,updatedAt"
      # `locate_by_name` also needs the run's name: gh calls it the
      # display title.
      NAME_FIELD = "displayTitle"
      # The event the generic workflow runs on; narrows the listing to
      # dispatches should a project ever add another trigger to its copy.
      EVENT = "workflow_dispatch"
      # How long `locate` waits for the listing to show the run.
      LOCATE_ATTEMPTS = 30
      LOCATE_INTERVAL_SECONDS = 2
      # How many recent dispatches `locate_by_name` reads through: a name
      # is minted per dispatch, so the run is among the newest unless that
      # many others landed in the seconds since.
      LOCATE_BY_NAME_LIMIT = 20
      # The scratch a download lands in before its files move over the
      # build's: a dot-directory under the store root.
      SCRATCH_PREFIX = ".fetch-"
      # The instant gh's `--log` puts before each line's text
      # (`2026-12-31T12:44:07.1234567Z `).
      LOG_TIMESTAMP = /\A\d{4}-\d{2}-\d{2}T[\d:.]+Z /

      Sleeper = T.type_alias { T.proc.params(seconds: Integer).void }

      # @param gh [Gh] over the project's checkout
      # @param sleeper [Proc] how `locate` waits between listings (injectable for tests)
      sig { params(gh: Gh, sleeper: Sleeper).void }
      def initialize(gh:, sleeper: ->(seconds) { Kernel.sleep(seconds) })
        @gh = gh
        @sleeper = sleeper
      end

      # Dispatch a workflow on a ref.
      #
      # @param workflow [String] the workflow's file name
      # @param inputs [Hash{String => String}]
      # @param ref [String, nil] the branch the run checks out; nil for the repo's default branch
      # @param repo [String, nil] `owner/repo` when not the checkout's
      # @return [void]
      # @raise [Gh::CommandFailedError] the forge refused (no such workflow on the ref, no permission)
      sig { params(workflow: String, inputs: T::Hash[String, String], ref: T.nilable(String), repo: T.nilable(String)).void }
      def dispatch(workflow:, inputs:, ref: nil, repo: nil)
        fields = inputs.flat_map { |name, value| ["-f", "#{name}=#{value}"] }
        @gh.capture(["workflow", "run", workflow, *(["--ref", ref] if ref), *repo_flag(repo), *fields])
      end

      # Whether a repo carries the workflow on its default branch, as far
      # as this identity can see: a repo it cannot read answers the same
      # as one without the file.
      #
      # @param workflow [String] the workflow's file name
      # @param repo [String] `owner/repo`
      # @return [Boolean]
      # @raise [Gh::CommandFailedError] the forge refused for another reason
      sig { params(workflow: String, repo: String).returns(T::Boolean) }
      def carries?(workflow:, repo:)
        @gh.capture(["api", "repos/#{repo}/actions/workflows/#{workflow}"])
        true
      rescue Gh::CommandFailedError => e
        raise unless e.message.include?(NOT_FOUND)

        false
      end

      # The run a dispatch on a snapshot branch made, once the forge lists it.
      #
      # @param workflow [String] the workflow's file name
      # @param branch [SnapshotBranch] the dispatch's ref
      # @return [WorkflowRun]
      # @raise [RunNotListedError]
      # @raise [Gh::CommandFailedError]
      # @raise [MalformedRunError]
      sig { params(workflow: String, branch: SnapshotBranch).returns(WorkflowRun) }
      def locate(workflow:, branch:)
        flags = ["--branch", branch.name, "--event", EVENT, "--limit", "1", "--json", FIELDS]
        poll_listing(workflow, "on #{branch}", flags) { |listed| listed.first }
      end

      # The run a dispatch made, found by the name the workflow gave it,
      # once the forge lists it.
      #
      # @param workflow [String] the workflow's file name
      # @param name [String] the run name the workflow computes from the dispatch's inputs
      # @param repo [String, nil] `owner/repo` when not the checkout's
      # @return [WorkflowRun] the newest run of that name
      # @raise [RunNotListedError]
      # @raise [Gh::CommandFailedError]
      # @raise [MalformedRunError]
      sig { params(workflow: String, name: String, repo: T.nilable(String)).returns(WorkflowRun) }
      def locate_by_name(workflow:, name:, repo: nil)
        flags = [*repo_flag(repo), "--event", EVENT, "--limit", LOCATE_BY_NAME_LIMIT.to_s, "--json", "#{FIELDS},#{NAME_FIELD}"]
        poll_listing(workflow, "named #{name.inspect}", flags) do |listed|
          listed.find { |record| record.is_a?(Hash) && record[NAME_FIELD] == name }
        end
      end

      # Follow a run to its end on the operator's terminal, then read its
      # verdict.
      #
      # @param run [WorkflowRun]
      # @return [WorkflowRun] the run as completed
      # @raise [WatchLostError]
      # @raise [Gh::CommandFailedError] the verdict could not be read
      # @raise [MalformedRunError]
      sig { params(run: WorkflowRun).returns(WorkflowRun) }
      def watch(run)
        begin
          @gh.stream(["run", "watch", run.id.to_s])
        rescue Gh::CommandFailedError => e
          raise WatchLostError, "lost the watch on #{run.url} (#{e.message}); the run continues on GitHub"
        end
        view(run)
      end

      # The run as the forge holds it now.
      #
      # @param run [WorkflowRun]
      # @param repo [String, nil] `owner/repo` when not the checkout's
      # @return [WorkflowRun]
      # @raise [Gh::CommandFailedError]
      # @raise [MalformedRunError]
      sig { params(run: WorkflowRun, repo: T.nilable(String)).returns(WorkflowRun) }
      def view(run, repo: nil)
        run_from(JSON.parse(@gh.capture(["run", "view", run.id.to_s, *repo_flag(repo), "--json", FIELDS])))
      rescue JSON::ParserError => e
        raise MalformedRunError, "gh run view answered with something that is not JSON: #{e.message}"
      end

      # What one step of a completed run printed, line by line, as the
      # forge kept it: gh's `--log` prefixes every line with the job, the
      # step and a timestamp, tab-separated, and this reads the lines of
      # the one step and drops the prefix — what a driver echoes of a
      # child run's own frame.
      #
      # @param run [WorkflowRun] completed
      # @param step [String] the step's name, as the workflow names it
      # @param repo [String, nil] `owner/repo` when not the checkout's
      # @return [Array<String>] the step's lines, in order; empty when the step printed nothing
      # @raise [Gh::CommandFailedError] the log is not readable (the run still going, or no permission)
      sig { params(run: WorkflowRun, step: String, repo: T.nilable(String)).returns(T::Array[String]) }
      def step_log(run, step:, repo: nil)
        @gh.capture(["run", "view", run.id.to_s, *repo_flag(repo), "--log"]).each_line(chomp: true).filter_map do |line|
          _job, step_name, text = line.split("\t", 3)
          next unless step_name == step && text

          text.sub(LOG_TIMESTAMP, "")
        end
      end

      # Download one artifact of a run into a directory, its files
      # replacing those of the same name already there. gh extracts into
      # the directory it is given and refuses a file that exists, so the
      # download lands in a scratch directory beside the destination — a
      # dot-directory, which the store never reads as a build — and each
      # file is moved over from there; the scratch goes however the
      # download ends.
      #
      # @param run [WorkflowRun]
      # @param name [String] the workflow artifact's name
      # @param into [Pathname] created when absent
      # @return [void]
      # @raise [Gh::CommandFailedError] no artifact of that name, or the run has none
      sig { params(run: WorkflowRun, name: String, into: Pathname).void }
      def download(run, name:, into:)
        into.mkpath
        scratch = Pathname(Dir.mktmpdir(SCRATCH_PREFIX, into.dirname.to_s))
        begin
          @gh.capture(["run", "download", run.id.to_s, "--name", name, "--dir", scratch.to_s])
          scratch.children.each { |file| FileUtils.mv(file, into / file.basename, force: true) }
        ensure
          FileUtils.rm_rf(scratch)
        end
      end

      private

      # List the workflow's runs until the block picks one out of the
      # listing, bounded by the locate wait.
      #
      # @param workflow [String] the workflow's file name
      # @param description [String] how the wanted run is told apart, for the refusal
      # @param flags [Array<String>] what narrows the listing and what it answers, after `--workflow`
      # @yieldparam listed [Array<Object>] one listing, newest first
      # @yieldreturn [Object, nil] the record of the wanted run, when listed
      # @return [WorkflowRun]
      # @raise [RunNotListedError]
      # @raise [Gh::CommandFailedError]
      # @raise [MalformedRunError]
      sig do
        params(workflow: String, description: String, flags: T::Array[String], pick: T.proc.params(listed: T::Array[T.untyped]).returns(T.untyped))
          .returns(WorkflowRun)
      end
      def poll_listing(workflow, description, flags, &pick)
        LOCATE_ATTEMPTS.times do |attempt|
          @sleeper.call(LOCATE_INTERVAL_SECONDS) if attempt.positive?
          listed = JSON.parse(@gh.capture(["run", "list", "--workflow", workflow, *flags]))
          run = pick.call(Array(listed))
          return run_from(run) if run
        end
        raise RunNotListedError,
          "GitHub listed no run of #{workflow} #{description} within #{LOCATE_ATTEMPTS * LOCATE_INTERVAL_SECONDS}s of the dispatch — " \
            "look at the workflow's Actions page"
      rescue JSON::ParserError => e
        raise MalformedRunError, "gh run list answered with something that is not JSON: #{e.message}"
      end

      # @param repo [String, nil]
      # @return [Array<String>] gh's repo flag, or nothing for the checkout's
      sig { params(repo: T.nilable(String)).returns(T::Array[String]) }
      def repo_flag(repo)
        repo ? ["-R", repo] : []
      end

      # @param record [Object] one object of gh's `--json` answer
      # @return [WorkflowRun]
      # @raise [MalformedRunError]
      sig { params(record: T.untyped).returns(WorkflowRun) }
      def run_from(record)
        raise MalformedRunError, "gh answered with #{record.inspect}, not a run" unless record.is_a?(Hash)

        WorkflowRun.new(
          id: Integer(record.fetch("databaseId")),
          url: record.fetch("url").to_s,
          status: record.fetch("status").to_s,
          conclusion: record["conclusion"].to_s.empty? ? nil : record["conclusion"].to_s,
          created_at: instant(record["createdAt"]),
          updated_at: instant(record["updatedAt"]),
        )
      rescue KeyError, ArgumentError, TypeError => e
        raise MalformedRunError, "gh answered with a run dev cannot read (#{e.message}): #{record.inspect}"
      end

      # @param value [Object] gh's ISO 8601 instant, or nothing
      # @return [Time, nil]
      # @raise [ArgumentError] an instant in another spelling
      sig { params(value: T.untyped).returns(T.nilable(Time)) }
      def instant(value)
        return nil if value.nil? || value.to_s.empty?

        Time.iso8601(value.to_s)
      end
    end
  end
end

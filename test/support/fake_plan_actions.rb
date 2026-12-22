# typed: false
# frozen_string_literal: true

require "json"
require "pathname"
require "dev/lifecycle"
require "dev/plan"

# A fake GitHub Actions for the plan workflow: the one world behind the two
# gh boundaries the dispatched executor reads it through — `gh` (a
# Dev::Lifecycle::Gh, what Lifecycle::WorkflowRuns dispatches and lists
# with) and `command_line` (a Dev::Plan::CommandLine, what GithubRuns
# reads the listing with). It behaves as the forge does, not as a script:
# a `workflow run` on a repo carrying the stub makes a queued run named by
# the stub's `run-name` scheme under its `concurrency` group; a repo
# without the stub (or one this identity cannot see) is `HTTP 404`
# everywhere; the listing is newest first and lags a dispatch by as many
# listings as the test says. The test moves runs along — `start`,
# `finish` — as runners and the job would, and reads back what the
# executor asked (`calls`) and dispatched (`dispatched`).
class FakePlanActions
  WORKFLOW = Dev::Plan::DispatchWorkflow::FILE_NAME
  NOT_FOUND = "gh: Not Found (HTTP 404)"

  # One run of the plan workflow, as GitHub holds it.
  class Run
    attr_reader :repo, :id, :inputs, :name, :group
    attr_accessor :status, :conclusion, :unlisted_for

    # The stub's `run-name` and `concurrency` expressions, over the inputs.
    def initialize(repo:, id:, inputs:, unlisted_for:)
      @repo = repo
      @id = id
      @inputs = inputs
      plan, node, dispatch_id = inputs.values_at("plan", "node", "id")
      @name = node.empty? ? "plan build #{plan} #{dispatch_id}" : "plan build-node #{plan} #{node} #{dispatch_id}"
      @group = node.empty? ? "plan-#{plan}" : "plan-node-#{node}"
      @status = "queued"
      @conclusion = nil
      @unlisted_for = unlisted_for
    end

    def url
      "https://github.com/#{repo}/actions/runs/#{id}"
    end

    def listed?
      unlisted_for.zero?
    end

    def in_flight?
      status != "completed"
    end
  end

  # The Lifecycle::Gh face: argv arrays, a string back, a refusal raised.
  class Gh < Dev::Lifecycle::Gh
    def initialize(world)
      super(root: Pathname("/nonexistent/checkout"))
      @world = world
    end

    def capture(argv, stdin: nil)
      @world.calls << argv
      case argv.first(2)
      when ["workflow", "run"] then @world.workflow_run(argv)
      when ["run", "list"] then @world.run_list(argv)
      else
        raise "FakePlanActions: gh #{argv.join(" ")} is not a call the plan workflow's executor makes" unless argv.first == "api"

        out, err, ok = @world.api(argv.fetch(1))
        raise Dev::Lifecycle::Gh::CommandFailedError, "gh #{argv.join(" ")} failed in #{root}: #{err}" unless ok

        out
      end
    end

    def stream(argv)
      capture(argv)
      nil
    end
  end

  # The Plan::CommandLine face: `gh api <path>`, `[out, err, ok]` back.
  class CommandLine
    def initialize(world)
      @world = world
    end

    def capture(*argv, stdin: nil)
      @world.calls << argv
      raise "FakePlanActions: #{argv.join(" ")} is not a call the plan workflow's runs reader makes" unless argv.first(2) == ["gh", "api"]

      @world.api(argv.fetch(2))
    end
  end

  attr_reader :gh, :command_line, :calls, :runs

  # @param carrying [Array<String>] the repos whose default branch carries the stub
  # @param listing_lag [Integer] how many listings a new run is absent from
  def initialize(carrying: [], listing_lag: 0)
    @carrying = carrying.dup
    @listing_lag = listing_lag
    @runs = []
    @calls = []
    @listings = 0
    @before_listing = {}
    @gh = Gh.new(self)
    @command_line = CommandLine.new(self)
  end

  # The world moves while the executor waits: the block runs once, right
  # before the listing of that ordinal is read — a runner picks a run up,
  # a job ends — so that listing is the first to show it.
  #
  # @param count [Integer] which listing, counting every listing of every repo
  # @yield [FakePlanActions] this world
  # @return [FakePlanActions] self
  def before_listing(count, &block)
    @before_listing[count] = block
    self
  end

  # A repo merges the stub.
  #
  # @param repo [String]
  # @return [FakePlanActions] self
  def carries(repo)
    @carrying << repo
    self
  end

  # A run as a driver's dispatch would make it, without a driver: what
  # another driver, or this one before it died, left on GitHub.
  #
  # @param dispatch [Dev::Plan::Dispatch]
  # @return [Run]
  def dispatched_by_another(dispatch)
    repo = (dispatch.node || dispatch.plan).owner_repo
    raise "#{repo} carries no stub" unless @carrying.include?(repo)

    enqueue(repo, dispatch.inputs)
  end

  # @return [Array<Run>] every run in dispatch order
  def dispatched
    @runs.dup
  end

  # A runner picked the run up. GitHub's concurrency group runs one at a
  # time: an earlier run of the group still in progress is a test's
  # mistake, so it raises.
  #
  # @param run [Run]
  # @return [void]
  def start(run)
    busy = @runs.find { |other| other != run && other.group == run.group && other.status == "in_progress" }
    raise "#{run.group} already has #{busy.url} in progress" if busy

    run.status = "in_progress"
  end

  # The run ended.
  #
  # @param run [Run]
  # @param conclusion [String] GitHub's word
  # @return [void]
  def finish(run, conclusion = "success")
    run.status = "completed"
    run.conclusion = conclusion
  end

  # @param argv [Array<String>] `workflow run <file> -R <repo> -f k=v …`
  # @return [String] what gh prints: nothing
  def workflow_run(argv)
    repo = flag(argv, "-R")
    raise Dev::Lifecycle::Gh::CommandFailedError, "gh #{argv.join(" ")} failed: #{NOT_FOUND}" unless @carrying.include?(repo)

    inputs = argv.each_cons(2).filter_map { |flag, value| value.split("=", 2) if flag == "-f" }.to_h
    enqueue(repo, inputs)
    ""
  end

  # @param argv [Array<String>] `run list --workflow <file> -R <repo> … --json <fields>`
  # @return [String] the listing, newest first, under gh's field names
  def run_list(argv)
    repo = flag(argv, "-R")
    limit = Integer(flag(argv, "--limit"))
    listing = listed(repo).first(limit).map do |run|
      { "databaseId" => run.id, "url" => run.url, "status" => run.status, "conclusion" => run.conclusion, "displayTitle" => run.name }
    end
    JSON.generate(listing)
  end

  # @param path [String] a REST path
  # @return [Array(String, String, Boolean)] out, err, ok
  def api(path)
    match = path.match(%r{\Arepos/(?<repo>[^/]+/[^/]+)/actions/workflows/#{Regexp.escape(WORKFLOW)}(?<rest>.*)\z})
    raise "FakePlanActions: #{path} is not a path the plan workflow's executor reads" if match.nil?
    return ["", NOT_FOUND, false] unless @carrying.include?(match[:repo])
    return [JSON.generate("id" => 7, "path" => ".github/workflows/#{WORKFLOW}"), "", true] if match[:rest].empty?

    runs = listed(match[:repo]).map do |run|
      { "display_title" => run.name, "status" => run.status, "conclusion" => run.conclusion, "html_url" => run.url }
    end
    [JSON.generate("workflow_runs" => runs), "", true]
  end

  private

  # @param repo [String]
  # @param inputs [Hash{String => String}]
  # @return [Run]
  def enqueue(repo, inputs)
    run = Run.new(repo: repo, id: 100 + @runs.size, inputs: inputs, unlisted_for: @listing_lag)
    @runs << run
    run
  end

  # One listing of a repo's runs, newest first; a run the listing lags
  # comes one listing closer.
  #
  # @param repo [String]
  # @return [Array<Run>]
  def listed(repo)
    @listings += 1
    @before_listing[@listings]&.call(self)
    in_repo = @runs.select { |run| run.repo == repo }
    visible = in_repo.select(&:listed?)
    in_repo.reject(&:listed?).each { |run| run.unlisted_for -= 1 }
    visible.reverse
  end

  # @param argv [Array<String>]
  # @param name [String]
  # @return [String] the flag's value
  def flag(argv, name)
    index = argv.index(name)
    raise "FakePlanActions: #{name} missing from gh #{argv.join(" ")}" if index.nil?

    argv.fetch(index + 1)
  end
end

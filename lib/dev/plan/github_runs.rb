# typed: strict
# frozen_string_literal: true

require "json"
require_relative "command_line"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "issue_ref"
require_relative "run"

module Dev
  module Plan
    # The plan workflow's runs as GitHub lists them, via the authenticated
    # `gh` CLI (GithubIssues' boundary, one class per resource): each
    # node's latest run, found by the name the stub gave it — the one
    # execution record GitHub keeps for a dispatched node (plans#104, *the
    # driver holds nothing GitHub does not*). What `dev plan push` reads
    # to refuse an edit under a node's running pass (dev#1079); the
    # dispatched executor (dev#1106) reads its `status` the same way.
    #
    # A repo without the stub lists nothing: none of its nodes was ever
    # dispatched there.
    class GithubRuns
      extend T::Sig

      class Error < RuntimeError; end

      # What GitHub says of a workflow the repo does not carry.
      NOT_FOUND = "HTTP 404"
      # GitHub's page ceiling; the listing is newest first, so one page
      # holds every node's latest run for a plan of any realistic size.
      PAGE = 100

      # @param executor [Dev::Plan::CommandLine] CLI boundary (injectable for tests)
      sig { params(executor: T.untyped).void }
      def initialize(executor: CommandLine.new)
        @executor = executor
      end

      # The latest run of each ref, read off its repo's listing of the
      # plan workflow — one listing per repo. A ref no run is named for
      # has no entry.
      #
      # @param refs [Array<IssueRef>] the nodes asked about
      # @return [Hash{IssueRef => Run}]
      # @raise [Error] when a listing cannot be read
      sig { params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def latest(refs)
        refs.group_by(&:owner_repo).each_with_object({}) do |(owner_repo, repo_refs), latest|
          runs_of(owner_repo).each do |subject, run|
            latest[subject] = run if repo_refs.include?(subject)
          end
        end
      end

      private

      # Every ref's latest run in one repo's listing — GitHub lists newest
      # first. A ref with a run still to end stands on its oldest such
      # run: a driver restarted in the dispatch window queues a second run
      # behind the first under the node's concurrency group, and the first
      # is the one doing the work (plans#104, *the second exits already
      # underway*); the newest run of a ref stands otherwise.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [Hash{IssueRef => Run}]
      # @raise [Error]
      sig { params(owner_repo: String).returns(T::Hash[IssueRef, Run]) }
      def runs_of(owner_repo)
        path = "repos/#{owner_repo}/actions/workflows/#{DispatchWorkflow::FILE_NAME}/runs" \
          "?event=#{DispatchWorkflow::EVENT}&per_page=#{PAGE}"
        out = gh_api(path)
        return {} if out.nil?

        runs = T.cast(JSON.parse(out).fetch("workflow_runs"), T::Array[T::Hash[String, T.untyped]])
        runs.each_with_object({}) do |data, latest|
          subject = Dispatch.subject_of(data.fetch("display_title").to_s)
          next unless subject

          run = to_run(data)
          standing = latest[subject]
          latest[subject] = run if standing.nil? || run.in_flight?
        end
      rescue JSON::ParserError, KeyError, TypeError => e
        raise Error, "unexpected gh api response: #{e.message}"
      end

      # @param data [Hash] a workflow run object
      # @return [Run]
      sig { params(data: T::Hash[String, T.untyped]).returns(Run) }
      def to_run(data)
        Run.as_listed(status: data.fetch("status").to_s, conclusion: data["conclusion"].to_s, url: data.fetch("html_url").to_s)
      end

      # @param path [String] API path
      # @return [String, nil] the response body; nil when the repo carries no such workflow
      # @raise [Error] on any other gh failure
      sig { params(path: String).returns(T.nilable(String)) }
      def gh_api(path)
        out, err, ok = @executor.capture("gh", "api", path)
        return out if ok
        return nil if err.include?(NOT_FOUND)

        raise Error, "gh CLI not found — install it with: brew install gh" if err.include?("No such file")
        raise Error, "gh is not authenticated — run: gh auth login" if err.include?("gh auth login")

        raise Error, "gh api #{path} failed: #{err.strip}"
      end
    end
  end
end

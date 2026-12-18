# typed: strict
# frozen_string_literal: true

module Dev
  # The Actions runner's job workspace in one runner dir — `_work`: the
  # job checkout (`_work/<repo>/<repo>`), the job's temp files (`_temp`),
  # the tool cache (`_tool`) and the actions it fetched (`_actions`). The
  # runner makes it on its first job; register grants a confined role's
  # identity cooperative access to it (JobIdentity#grant_work_tree!);
  # unregister removes it with the enrollment (RunnerTeardown), and
  # `register --dir <the same dir>` keeps it — the in-place re-enrollment.
  #
  # What it holds is the family's to say (dev#1061). For a build host it
  # is the build cache: the repo's workflow checks out with `clean:
  # false` and keeps its build state in the job checkout (snappy's
  # `Intermediate/`, cellbound-3d's `Saved/`) — tens of minutes to hours
  # of state bound to its absolute path (dev#756), so warm only at this
  # path. For any other role it is scratch: an agent's durable state is
  # its identity's own (ai-flow's persistent workspaces, the data root).
  #
  # Which repo it holds is the tree's own to say (.checkout_of, dev#1065):
  # the runner tracks every repo it served under
  # `_work/_PipelineMapping/<owner>/<repo>/PipelineFolder.json`, rewritten
  # on each job, and checks the repo out under `_work/<repo>/<repo>`.
  class RunnerWorkTree
    extend T::Sig

    # The dir's name under the runner dir, as the runner names it.
    DIR_NAME = "_work"

    # What a build host's tree holds, and what any other role's does.
    BUILD_CACHE = "the build cache — the job checkout and its build state, warm only at this path"
    SCRATCH = "scratch — the job checkout, _temp, _tool and _actions"

    # The runner's tracking of the repos it served, under the tree.
    PIPELINE_MAPPING = "_PipelineMapping"

    # The tracking file under `_PipelineMapping/<owner>/<repo>/`.
    TRACKING_FILE = "PipelineFolder.json"

    # A git remote at github.com, in either spelling the checkout action
    # writes: `https://github.com/owner/repo` or `git@github.com:owner/repo`,
    # `.git` or not.
    GITHUB_REMOTE = T.let(%r{github\.com[/:](?<repo>[^/\s]+/[^/\s]+?)(?:\.git)?\s*\z}, Regexp)

    class << self
      extend T::Sig

      # The repo a runner dir's tree last served, as `owner/repo`: the
      # newest tracking entry, else the one job checkout's `origin` remote
      # (a tree from a runner that tracked nothing). nil when the tree
      # holds no checkout — or none this account can read, which for the
      # status reader is the same fact: nothing names a repo.
      #
      # @param runner_dir [String] the absolute runner dir
      # @return [String, nil]
      sig { params(runner_dir: String).returns(T.nilable(String)) }
      def checkout_of(runner_dir)
        work = File.join(runner_dir, DIR_NAME)
        tracked_repo(work) || checked_out_repo(work)
      rescue SystemCallError
        nil
      end

      private

      # The repo of the newest `_PipelineMapping/<owner>/<repo>/` entry.
      #
      # @param work [String] the tree
      # @return [String, nil]
      sig { params(work: String).returns(T.nilable(String)) }
      def tracked_repo(work)
        tracking = Dir.glob(File.join(work, PIPELINE_MAPPING, "*", "*", TRACKING_FILE)).max_by { |file| File.mtime(file) }
        return nil unless tracking

        repo_dir = File.dirname(tracking)
        "#{File.basename(File.dirname(repo_dir))}/#{File.basename(repo_dir)}"
      end

      # The repo the one job checkout's `origin` points at: `_work/<name>/<name>/.git/config`.
      #
      # @param work [String] the tree
      # @return [String, nil]
      sig { params(work: String).returns(T.nilable(String)) }
      def checked_out_repo(work)
        configs = Dir.glob(File.join(work, "*", "*", ".git", "config")).select do |config|
          checkout = File.dirname(File.dirname(config))
          File.basename(checkout) == File.basename(File.dirname(checkout))
        end
        configs.filter_map { |config| remote_repo(File.read(config)) }.first
      end

      # The `owner/repo` of a git config's first github.com remote url.
      #
      # @param config [String] the config's text
      # @return [String, nil]
      sig { params(config: String).returns(T.nilable(String)) }
      def remote_repo(config)
        config.each_line do |line|
          key, value = line.split("=", 2)
          next unless key && value && key.strip == "url"

          match = GITHUB_REMOTE.match(value)
          return T.must(match[:repo]) if match
        end
        nil
      end
    end

    # The runner dir the tree sits in.
    sig { returns(String) }
    attr_reader :runner_dir

    # @param runner_dir [String] the absolute runner dir
    # @param build_host [Boolean] whether the slot is a build host's (the
    #   tree holds the build cache) rather than another role's (scratch)
    sig { params(runner_dir: String, build_host: T::Boolean).void }
    def initialize(runner_dir:, build_host:)
      @runner_dir = runner_dir
      @build_host = build_host
    end

    # @return [String] the tree's absolute path
    sig { returns(String) }
    def path
      File.join(@runner_dir, DIR_NAME)
    end

    # Whether the runner has made the tree yet (its first job does).
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def exist?
      Dir.exist?(path)
    end

    # What the tree holds, by the slot's family: the build cache for a
    # build host, scratch for any other role.
    #
    # @return [String]
    sig { returns(String) }
    def holds
      @build_host ? BUILD_CACHE : SCRATCH
    end
  end
end

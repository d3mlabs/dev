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
  class RunnerWorkTree
    extend T::Sig

    # The dir's name under the runner dir, as the runner names it.
    DIR_NAME = "_work"

    # What a build host's tree holds, and what any other role's does.
    BUILD_CACHE = "the build cache — the job checkout and its build state, warm only at this path"
    SCRATCH = "scratch — the job checkout, _temp, _tool and _actions"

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

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Dev
  # One GitHub Actions job: the run it belongs to, the attempt of that run,
  # and the job's name within the workflow, under the repository that
  # dispatched it. What a job states about itself when it holds a store
  # tree (a lease), and what `dev cache status` names as the holder.
  class ActionsJob < T::Struct
    extend T::Sig

    const :run_id, String
    const :attempt, String
    const :name, String
    const :repository, String

    # A word safe as a filename that identifies this job and attempt: the
    # identity's parts joined by dashes, every run of other characters
    # collapsed to one dash.
    #
    # @return [String]
    sig { returns(String) }
    def lease_holder
      [repository, run_id, attempt, name].join("-").gsub(/[^A-Za-z0-9._-]+/, "-").gsub(/-{2,}/, "-").gsub(/\A-|-\z/, "")
    end

    # @return [String] "<repository> run <id> (<job>)"
    sig { returns(String) }
    def to_s
      "#{repository} run #{run_id} (#{name})"
    end
  end

  # Whether this dev process runs inside a GitHub Actions job — the
  # generic lifecycle workflow's, or any other — and which job. One fact,
  # read where the job changes what dev does: the Actions transport refuses
  # to carry a verb out of a job (Cli::Transport::ActionsRunner — a job
  # dispatching a job would hide a misprovisioned runner behind a loop),
  # and the store leases the trees a job binds to the job.
  #
  # Read from GitHub's own variables: `GITHUB_ACTIONS=true` is the marker
  # every job carries on every runner kind, declared by the runner, never
  # inferred from a hostname or a user; `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`,
  # `GITHUB_JOB` and `GITHUB_REPOSITORY` name the job.
  module ActionsJobContext
    extend T::Sig

    MARKER = "GITHUB_ACTIONS"
    RUN_ID = "GITHUB_RUN_ID"
    RUN_ATTEMPT = "GITHUB_RUN_ATTEMPT"
    JOB = "GITHUB_JOB"
    REPOSITORY = "GITHUB_REPOSITORY"
    SERVER_URL = "GITHUB_SERVER_URL"
    DEFAULT_SERVER_URL = "https://github.com"

    class << self
      extend T::Sig

      # Whether the given environment carries the job marker.
      #
      # @param env [Hash{String => String}] the environment to read, the
      #   process's own by default
      # @return [Boolean]
      sig { params(env: T::Hash[String, String]).returns(T::Boolean) }
      def inside?(env = ENV.to_h)
        env[MARKER] == "true"
      end

      # The job this process runs in, or nil outside a job (or in one that
      # does not name itself fully, which no GitHub runner produces).
      #
      # @param env [Hash{String => String}] the environment to read, the
      #   process's own by default
      # @return [Dev::ActionsJob, nil]
      sig { params(env: T::Hash[String, String]).returns(T.nilable(ActionsJob)) }
      def job(env = ENV.to_h)
        return nil unless inside?(env)

        run_id = env[RUN_ID]
        name = env[JOB]
        repository = env[REPOSITORY]
        return nil if run_id.nil? || name.nil? || repository.nil?

        ActionsJob.new(run_id:, attempt: env.fetch(RUN_ATTEMPT, "1"), name:, repository:)
      end

      # The page of the run this process runs in:
      # `GITHUB_SERVER_URL/GITHUB_REPOSITORY/actions/runs/GITHUB_RUN_ID`.
      #
      # @param env [Hash{String => String}] the environment to read, the
      #   process's own by default
      # @return [String, nil] nil outside a job
      sig { params(env: T::Hash[String, String]).returns(T.nilable(String)) }
      def run_url(env = ENV.to_h)
        current = job(env)
        return nil if current.nil?

        "#{env.fetch(SERVER_URL, DEFAULT_SERVER_URL)}/#{current.repository}/actions/runs/#{current.run_id}"
      end
    end
  end
end

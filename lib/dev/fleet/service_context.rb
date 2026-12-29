# typed: strict
# frozen_string_literal: true

require "dev/job_gh_token"
require "dev/runner_setup"

module Dev
  module Fleet
    # What a job on the fleet's management slot can do, tried from the
    # session the service gives it rather than the operator's own
    # (dev#1208): the listener hands a job the PATH `config.sh` captured
    # (the dir's `.path`) and the lines of the dir's `.env`, nothing of
    # the login shell — so the check runs `dev --version` and `gh auth
    # status` under `env -i` with exactly those, the operator's HOME, USER
    # and LOGNAME beside them. dev is this dev's own `bin/dev`: the one
    # with the verbs the deploy will run, which the job's PATH may not
    # carry yet.
    #
    # Either failing, `join` does not finish: the slot would take the
    # deploy's job and fail it where nobody is watching. The remedy is the
    # OS's — on a Mac the LaunchAgent cannot read the login keychain, so
    # the credential is `GH_TOKEN` in the slot's `.env` (JobGhToken); on
    # Linux the unit runs as the operator and gh reads the operator's
    # `~/.config/gh/hosts.yml`, which a keyring-backed login leaves empty.
    class ServiceContext
      extend T::Sig

      # `dev --version` or `gh auth status` failed in the service's session.
      class ServiceContextError < RuntimeError; end

      # The PATH config.sh captured at registration: the job's PATH.
      PATH_FILE = ".path"

      # This dev's own entry point (Plan::ChildDev::OWN_DEV's rule).
      DEV_BIN = T.let(File.expand_path(File.join(T.must(__dir__), "..", "..", "..", "bin", "dev")), String)

      # The commands the deploy's job needs, in the order they are tried.
      DEV_CHECK = T.let(["--version"].freeze, T::Array[String])
      GH_CHECK = T.let(%w[gh auth status].freeze, T::Array[String])

      # @param runner_dir [String] the management slot's dir
      # @param operator [String] the user the slot's service runs as
      # @param home [String] the operator's home
      # @param host_os [String] "darwin" or "linux": which remedy a failure names
      # @param executor [#capture] CLI boundary (RunnerSetup::Executor's shape)
      # @param dev_bin [String] dev's entry point
      sig { params(runner_dir: String, operator: String, home: String, host_os: String, executor: T.untyped, dev_bin: String).void }
      def initialize(runner_dir:, operator:, home:, host_os:, executor: RunnerSetup::Executor.new, dev_bin: DEV_BIN)
        @runner_dir = runner_dir
        @operator = operator
        @home = home
        @host_os = host_os
        @exec = executor
        @dev_bin = dev_bin
      end

      # The environment a job gets, as `env -i` spells it: HOME, USER and
      # LOGNAME of the operator, PATH from the dir's `.path` (the
      # process's own when config.sh wrote none), then every line of the
      # dir's `.env`.
      #
      # @return [Array<String>] `KEY=value` assignments
      sig { returns(T::Array[String]) }
      def environment
        path_file = File.join(@runner_dir, PATH_FILE)
        path = File.file?(path_file) ? File.read(path_file).strip : ENV.fetch("PATH", "")
        env_file = File.join(@runner_dir, JobGhToken::ENV_FILE)
        exported = File.file?(env_file) ? File.read(env_file).each_line(chomp: true).reject(&:empty?) : []
        ["HOME=#{@home}", "USER=#{@operator}", "LOGNAME=#{@operator}", "PATH=#{path}"] + exported
      end

      # The argv that runs a command as the job would.
      #
      # @param command [Array<String>]
      # @return [Array<String>]
      sig { params(command: T::Array[String]).returns(T::Array[String]) }
      def argv(command)
        ["env", "-i", *environment, *command]
      end

      # Try both commands; the first failing one is the refusal.
      #
      # @return [void]
      # @raise [ServiceContextError] naming the command and the OS's remedy
      sig { void }
      def check!
        run!([@dev_bin, *DEV_CHECK], "dev --version", dev_remedy)
        run!(GH_CHECK, GH_CHECK.join(" "), gh_remedy)
      end

      private

      # @param command [Array<String>]
      # @param label [String] the command as the refusal names it
      # @param remedy [String]
      # @return [void]
      # @raise [ServiceContextError]
      sig { params(command: T::Array[String], label: String, remedy: String).void }
      def run!(command, label, remedy)
        out, err, ok = @exec.capture(*argv(command))
        return if ok

        output = "#{out}\n#{err}".strip
        raise ServiceContextError,
          "`#{label}` fails in the management slot's service session (as #{@operator}, #{session}): #{output.empty? ? "no output" : output}\n  #{remedy}"
      end

      # @return [String] the service's session, by OS
      sig { returns(String) }
      def session
        @host_os == "darwin" ? "the LaunchAgent's" : "the systemd unit's"
      end

      # @return [String]
      sig { returns(String) }
      def dev_remedy
        "the job's PATH is #{File.join(@runner_dir, PATH_FILE)}, captured at registration: put dev's prefix on #{@operator}'s PATH and re-run `dev runner join`"
      end

      # @return [String]
      sig { returns(String) }
      def gh_remedy
        if @host_os == "darwin"
          "the LaunchAgent cannot read #{@operator}'s login keychain: the job's credential is #{JobGhToken::KEY} in " \
            "#{File.join(@runner_dir, JobGhToken::ENV_FILE)} — re-run `dev runner join` and give it the token when asked"
        else
          "the unit runs as #{@operator} with no keyring: log gh in with file storage — " \
            "`gh auth login` writes #{File.join(@home, ".config", "gh", "hosts.yml")} when no keyring answers"
        end
      end
    end
  end
end

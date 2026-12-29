# typed: strict
# frozen_string_literal: true

require "tempfile"

require "dev/privileged_steps"
require "dev/runner_discovery"
require "dev/runner_setup"
require "dev/ui"

module Dev
  # The operator's sudoers edge on a Linux fleet host (dev#1208): what
  # lets a job on the fleet's management slot — a service, no terminal,
  # running as the operator — perform `dev runner apply`, whose `register`
  # opens `dev runner up`'s sudo session and runs the host's admin steps.
  # A human at the terminal types a password for that session; the
  # service cannot, so the drop-in grants the operator, without a
  # password, exactly the commands those steps run as root
  # (ROOT_COMMANDS, by their Debian paths — the ones sudo's secure_path
  # resolves them to) and each enrollment's `svc.sh` (SVC_GLOB under the
  # homes enrollments live in), plus the runner user as whom the host
  # rule's commands run (RunnerUser#sudo_argv). `verifypw=any` lets the
  # session's `sudo -n -v` pass on these rules while the operator's
  # password rule for everything else stays as it was.
  #
  # The edge is as wide as what its commands can do — `install`, `chown`
  # and `find -exec` as root are root — so it exists for the operator
  # alone, the host's admin already, and never for a job identity or the
  # runner user. Written by `join`, converged by `dev runner up` on a host
  # that keeps a fleet record, and read by `status` as a host fact
  # (#probe_argv against #content): staged and `visudo -c`-checked before
  # it lands root-owned 0440, as every drop-in dev writes is.
  class OperatorEdge
    extend T::Sig

    PATH = "/etc/sudoers.d/dev-fleet-operator"
    MODE = "0440"
    TAGS = T.let(%w[NOPASSWD SETENV].freeze, T::Array[String])

    # What `dev runner up` runs as root, by the step that runs it: the
    # session's own validation needs no rule; the runner user's creation
    # (`groupadd`, `useradd`, `usermod`), its profile and the job
    # identities' drop-ins (`install`, `visudo`, `mkdir`, `chown`, `chgrp`,
    # `chmod`, `find`), the data root and the engine's packages
    # (`apt-get`, `curl`, `systemctl`), and the drop-in this edge probes
    # itself with (`cat`).
    ROOT_COMMANDS = T.let(
      %w[
        /usr/bin/apt-get /usr/bin/cat /usr/bin/chgrp /usr/bin/chmod /usr/bin/chown /usr/bin/curl /usr/bin/find
        /usr/sbin/groupadd /usr/bin/install /usr/bin/mkdir /usr/bin/systemctl /usr/sbin/useradd /usr/sbin/usermod /usr/sbin/visudo
      ].freeze,
      T::Array[String],
    )

    # Each enrollment's service script, relative to the home it is under
    # (RunnerDiscovery::DIR_GLOBS): `svc.sh install <user>` and `svc.sh
    # stop|start|uninstall` run as root on Linux (RunnerSetup.service_argv).
    SVC_GLOB = T.let("#{RunnerDiscovery::DIR_STEM}*/svc.sh".freeze, String)

    sig { returns(String) }
    attr_reader :operator

    # @param operator [String] the operator: the user the management slot's service runs as
    # @param runner_user [String] the host rule's user, as whom `up`'s host-rule commands run
    # @param homes [Array<String>] the homes enrollments live under: the operator's and the runner user's
    # @param steps [Dev::PrivilegedSteps] the sudo contract the drop-in is written through
    # @param executor [#capture] CLI boundary for the probe (RunnerSetup::Executor's shape)
    sig { params(operator: String, runner_user: String, homes: T::Array[String], steps: PrivilegedSteps, executor: T.untyped).void }
    def initialize(operator:, runner_user:, homes:, steps: PrivilegedSteps.new(purpose: "grant #{operator} the fleet's edge"),
                   executor: RunnerSetup::Executor.new)
      @operator = operator
      @runner_user = runner_user
      @homes = homes
      @steps = steps
      @exec = executor
    end

    # The drop-in's content, whole: compared whole, so a drop-in an
    # earlier dev wrote with another set is replaced.
    #
    # @return [String]
    sig { returns(String) }
    def content
      commands = ROOT_COMMANDS + @homes.uniq.sort.map { |home| File.join(home, SVC_GLOB) }
      lines = [
        "Defaults:#{@operator} verifypw=any",
        "#{@operator} ALL=(root) #{TAGS.join(":")}: #{commands.join(", ")}",
        "#{@operator} ALL=(#{@runner_user}) #{TAGS.join(":")}: ALL",
      ]
      "#{lines.join("\n")}\n"
    end

    # How the drop-in is read back without a prompt: `cat` as root is one
    # of the edge's own commands, so the probe passes exactly when the
    # edge is there, and a refusal is the finding.
    #
    # @return [Array<String>]
    sig { returns(T::Array[String]) }
    def probe_argv
      ["sudo", "-n", "cat", PATH]
    end

    # Whether a listing of the drop-in is this edge.
    #
    # @param listing [String] what the probe printed ("" when it was refused)
    # @return [Boolean]
    sig { params(listing: String).returns(T::Boolean) }
    def converged?(listing)
      listing == content
    end

    # Whether the drop-in is there, as the probe reads it.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def present?
      out, _err, ok = @exec.capture(*probe_argv)
      return false unless ok

      converged?(out)
    end

    # Write the drop-in when it is not as it should be: staged,
    # `visudo -c`-checked (a bad sudoers file locks sudo out of the whole
    # box), then installed root-owned 0440 in the steps' session.
    #
    # @param ui [Ui]
    # @return [void]
    # @raise [PrivilegedSteps::StepFailedError]
    # @raise [PrivilegedSteps::SudoRequiredError]
    sig { params(ui: Ui).void }
    def ensure!(ui:)
      if present?
        ui.note("{{v}} #{@operator}'s sudoers edge in place (#{PATH})")
        return
      end

      ui.step("Installing #{@operator}'s sudoers edge (#{PATH})") do
        @steps.session!
        Tempfile.create("dev-fleet-operator") do |staging|
          staging.write(content)
          staging.flush
          File.chmod(0o644, staging.path)
          @steps.step!("sudo", "visudo", "-c", "-f", staging.path)
          @steps.step!("sudo", "install", "-m", MODE, "-o", "root", staging.path, PATH)
        end
      end
    end
  end
end

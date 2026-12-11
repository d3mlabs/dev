# typed: strict
# frozen_string_literal: true

require "stringio"
require "tempfile"

require "dev/data_root"
require "dev/job_identity"
require "dev/runner_user"
require "dev/tap_trust"

module Dev
  class JobIdentity
    # A job identity on a Linux dev host: the same facts as the Mac's,
    # established with the host's own CLIs — `useradd` and `usermod` for
    # the identities, the same visudo-staged sudoers drop-in, a systemd
    # unit drop-in for the service env. Three identities meet here: the
    # operator registers, the *runner user* owns the enrollment and its
    # service — so the spawn edge is `runner → <user>`, and it is the only
    # edge: the runner user is in the docker group, root-equivalent on the
    # host, so a brew write as that user (formulae are Ruby) would be the
    # two-hop path to the socket the job identity exists to close. The
    # identity reads the runner user's Linuxbrew prefix and holds nothing
    # on the host.
    #
    # Nothing is provisioned for the data root: `/var/lib/dev` and its
    # group exist from LinuxDataRootProvisioner (the `dev up` and
    # `register` on this host before this step), so the identity joins the
    # group and the root's shape is asserted, never changed.
    #
    # No engine step. The identity needs an engine only for an image-built
    # repo, and the only engine on a Linux box is the runner user's rootful
    # docker, whose socket is root-equivalent — handing it across the UID
    # line would make the job identity decorative. A served repo that pins
    # an image gets the in-container adapter instead (InContainer, chosen
    # by JobIdentity.for_host): the project's container is the identity
    # there. Asked for an engine anyway, this adapter refuses.
    class Linux < JobIdentity
      extend T::Sig

      # A host-user identity on Linux was asked for an engine: this host
      # has none to offer one, and an image-built repo's identity is the
      # project's container (InContainer), never a user on the host.
      class NoEngineError < RuntimeError; end

      # The data root is not the cooperative space the identity reads
      # through the group — missing, another group's, or not setgid.
      class DataRootNotSharedError < RuntimeError; end

      # Where systemd reads unit drop-ins from.
      SYSTEMD_DIR = "/etc/systemd/system"

      # The drop-in file dev owns under `<unit>.d/`; everything else in the
      # unit is svc.sh's. Named as the agent host bootstrap this class grew
      # from named it, so a host converged before the rename is rewritten
      # in place.
      DROP_IN_NAME = "ai-flow-agent.conf"

      # The one explanation, for the engine refusal and the status line.
      NO_ENGINE_MESSAGE = "a job identity's user has no engine of its own on a Linux host — the only engine " \
        "here is the runner user's docker, whose socket is root-equivalent across the user line. An " \
        "image-built repo's identity is the project's container (JobIdentity::InContainer, chosen by " \
        "JobIdentity.for_host for a checkout that pins an image), never a user on this host."

      # Every command run as the identity starts from `/`: sudo keeps the
      # caller's cwd, which is the operator's checkout under a home the
      # identity cannot enter, and brew refuses to run from a directory it
      # cannot stat (the RunnerUser rule). GNU env is a given on Linux.
      AS_USER_PRELUDE = T.let(%w[env -C /].freeze, T::Array[String])

      # POSIX ACLs: the tool that sets a dir's default entries, and the apt
      # package that ships it.
      SETFACL = "setfacl"
      ACL_PACKAGE = "acl"

      # @param user [String] the OS user to provision
      # @param runner_user [String] the host rule's runner user (RunnerUser),
      #   whose service spawns the identity
      # @param executor [#run, #quiet?, #capture] admin CLI seam
      # @param ui [Ui] where the convergence is told (JobIdentity)
      # @param data_root [String] the host's data root (DataRoot::LINUX_ROOT)
      # @param systemd_dir [String] where unit drop-ins land
      # @param brew_executable [String, nil] the host's brew binary
      #   (RunnerUser.brew_path; nil = no lock dir to share, no tap to trust)
      # @param owner_of [Proc] who owns a path (injectable for tests)
      # @param tap [Dev::TapTrust::Tap, nil] the deployment's tap; nil for none
      sig do
        params(
          user: String, ui: Ui,
          runner_user: String,
          executor: T.untyped,
          data_root: String,
          systemd_dir: String,
          brew_executable: T.nilable(String),
          owner_of: RunnerUser::OwnerOf,
          tap: T.nilable(TapTrust::Tap),
        ).void
      end
      def initialize(user:, ui:, runner_user: RunnerUser::DEFAULT_NAME,
                     executor: Executor.new,
                     data_root: DataRoot::LINUX_ROOT, systemd_dir: SYSTEMD_DIR,
                     brew_executable: RunnerUser.brew_path,
                     owner_of: ->(path) { RunnerUser.owner_of(path) },
                     tap: TapTrust.deployment_tap)
        super(user: user, runner_user: runner_user, executor: executor, ui: ui, data_root: data_root,
          brew_executable: brew_executable, owner_of: owner_of, tap: tap, as_user_prelude: AS_USER_PRELUDE)
        @systemd_dir = systemd_dir
      end

      # Refused: see the class comment.
      #
      # @param cpus [Integer, nil] unused
      # @param memory_gib [Integer, nil] unused
      # @param disk_gib [Integer, nil] unused
      # @return [void]
      # @raise [NoEngineError] always
      sig { override.params(cpus: T.nilable(Integer), memory_gib: T.nilable(Integer), disk_gib: T.nilable(Integer)).void }
      def ensure_engine!(cpus: nil, memory_gib: nil, disk_gib: nil)
        raise NoEngineError, NO_ENGINE_MESSAGE
      end

      # @param member [String] a user name
      # @return [Boolean]
      sig { override.params(member: String).returns(T::Boolean) }
      def group_member?(member)
        @executor.capture("id", "-nG", member).split.include?(DataRoot::GROUP)
      end

      # @return [Boolean] never — there is no engine to converge
      sig { override.returns(T::Boolean) }
      def engine_converged?
        false
      end

      # @return [String]
      sig { override.returns(String) }
      def engine_fact
        "engine: #{NO_ENGINE_MESSAGE}"
      end

      # The systemd drop-in content: a 002 umask (a service's umask is not
      # the login's, so Ubuntu's 002 default does not reach it — without
      # this the runner user's next `dev up` hits a tree the identity wrote
      # 755) and #service_env, one `Environment=` each.
      #
      # @param slot [Integer] 1-based
      # @return [String]
      sig { params(slot: Integer).returns(String) }
      def drop_in_content(slot)
        lines = ["[Service]", "UMask=0002"]
        service_env(slot).each { |key, value| lines << "Environment=#{key}=#{value}" }
        "#{lines.join("\n")}\n"
      end

      private

      # A login shell and a home of its own; no supplementary group yet
      # (the cooperative group is the next step's), no sudo, no password.
      # "Hidden" has no Linux meaning.
      sig { override.void }
      def create_user!
        step!("sudo", "useradd", "-m", "-s", "/bin/bash", @user)
      end

      sig { override.returns(T::Boolean) }
      def group_exists?
        @executor.quiet?("getent", "group", DataRoot::GROUP)
      end

      # The provisioner made it; this is the belt for a host whose root
      # came from elsewhere.
      sig { override.void }
      def create_group!
        step!("sudo", "groupadd", "-f", DataRoot::GROUP)
      end

      # @param member [String]
      sig { override.params(member: String).void }
      def add_group_member!(member)
        step!("sudo", "usermod", "-aG", DataRoot::GROUP, member)
      end

      # Nothing to create: the root is LinuxDataRootProvisioner's, in the
      # group, setgid and group-writable (`<owner>:dev 2775`). Asserted,
      # because the identity reads the store through that group and dev
      # never re-owns a root.
      #
      # @raise [DataRootNotSharedError] when the root is not that shape
      sig { override.void }
      def ensure_data_root!
        return if cooperative_dir?(@data_root)

        raise DataRootNotSharedError,
          "#{@data_root} is not shared with group #{DataRoot::GROUP} (setgid, group-writable) — #{@user} reads the " \
          "store through that group. Run `dev up` on this host once (LinuxDataRootProvisioner shares the root), " \
          "then re-run dev runner register."
      end

      # The runner service's unit gets a drop-in (`<unit>.d/ai-flow-agent.conf`)
      # carrying #drop_in_content, root-owned 0644, applied between a
      # service stop and start with a daemon-reload in between so systemd
      # rereads it. The unit's name is the `.service` record svc.sh wrote
      # (the bare unit name, `.service` suffix included). svc.sh needs root
      # on Linux (RunnerSetup.service_argv). A drop-in already saying this
      # is left alone — the service is not bounced for nothing.
      #
      # @param runner_dir [String]
      # @param slot [Integer] which of the host's slots this runner is
      # @raise [StepFailedError] when no service was installed in runner_dir
      sig { override.params(runner_dir: String, slot: Integer).void }
      def configure_service!(runner_dir, slot)
        unit = service_record(runner_dir)
        unit = "#{unit}.service" unless unit.end_with?(".service")
        drop_in = File.join(@systemd_dir, "#{unit}.d", DROP_IN_NAME)
        desired = drop_in_content(slot)
        return if File.exist?(drop_in) && File.read(drop_in) == desired

        env = service_env(slot)
        @ui.step("Writing UMask 0002 + #{env.map { |key, value| "#{key}=#{value}" }.join(" + ")} into #{drop_in}") do
          step!("sudo", "./svc.sh", "stop", chdir: runner_dir)
          step!("sudo", "install", "-d", "-m", "0755", File.dirname(drop_in))
          Tempfile.create("ai-flow-agent-dropin") do |staging|
            staging.write(desired)
            staging.flush
            File.chmod(0o644, staging.path)
            step!("sudo", "install", "-m", "0644", staging.path, drop_in)
          end
          step!("sudo", "systemctl", "daemon-reload")
          step!("sudo", "./svc.sh", "start", chdir: runner_dir)
        end
      end

      # GNU stat: the group name and the symbolic mode.
      #
      # @param path [String]
      # @return [Array<String>]
      sig { override.params(path: String).returns(T::Array[String]) }
      def stat_argv(path)
        ["stat", "-c", "%G %A", path]
      end

      # The dir's default ACL grants its owning group write: `getfacl -d`
      # lists the default entries alone (`-c` without the header, `-p`
      # the path unescaped), and the owning-group entry is `group::<perms>`
      # — the dir is the group's already (setgid), so no named entry is
      # needed. A default ACL overrides the creator's umask: the new
      # file's group bits come from the entry, masked by the create mode.
      #
      # @param dir [String]
      # @return [Boolean]
      sig { override.params(dir: String).returns(T::Boolean) }
      def locks_inherit_group_write?(dir)
        entry = @executor.capture("getfacl", "-d", "-c", "-p", dir).lines.find { |line| line.start_with?("group::") }
        return false if entry.nil?

        entry.split("::", 2).fetch(1, "").include?("w")
      end

      # `setfacl -d` on the dir, after the `acl` package where the host
      # lacks it (Ubuntu's minimal images ship without `setfacl`).
      #
      # @param dir [String]
      sig { override.params(dir: String).void }
      def grant_inherited_group_write!(dir)
        step!("sudo", "apt-get", "install", "-y", ACL_PACKAGE) unless @executor.quiet?("which", SETFACL)
        step!("sudo", SETFACL, "-d", "-m", "g::rwx", dir)
      end
    end
  end
end

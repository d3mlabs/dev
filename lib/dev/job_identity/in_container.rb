# typed: strict
# frozen_string_literal: true

require "dev/data_root"
require "dev/job_identity"
require "dev/job_identity/linux"
require "dev/runner_user"

module Dev
  class JobIdentity
    # A job identity on a Linux dev host for a checkout that pins an
    # image: the project's container is the identity (plans#61). The
    # dispatcher does not sudo to a user — it execs the agent into the
    # checkout's persistent container, where the image's user carries the
    # runner user's own ids (ContainerUserAligner) and sees the three
    # mounts every build command sees: the data root, the checkout at its
    # own path, the Linuxbrew prefix volume. No docker socket, no sudo, no
    # runner or operator home — the mount namespace is the boundary, a
    # tighter one than the uid line the host-user adapters draw.
    #
    # So this adapter converges less than Linux does and nothing new: no
    # OS user (the role's `job_identity:` name is kept for the frame, the
    # record and status, and names nothing on the host), no sudoers edge
    # (there is no user to reach), no brew lock dir and no tap trust (the
    # identity is not a brew user on the host). It keeps the runner user
    # in the data root's group and the root's cooperative shape — what the
    # container writes the tree and the store through — and after
    # enrollment the `_work` grant and the service env, which names the
    # spawn in place of the user: AGENT_SPAWN_ENV=CONTAINER_SPAWN, the
    # group, the slot. A slot re-registered from a host-user drop-in to
    # this one has its drop-in rewritten (Linux#configure_service!
    # compares); a user or edge an earlier host-user register made on the
    # same box is another slot's and is left alone.
    #
    # The engine step is a fact, not a convergence: the engine register
    # already brought up for the checkout (EngineProvisioner) is the
    # runner user's, and the container the agent enters is the one the
    # job's own `dev up` keeps for its checkout.
    class InContainer < Linux
      extend T::Sig

      # The engine fact: what register says in the identity's frame and
      # `dev runner status` prints on its engine line.
      IN_CONTAINER_FACT = "in-container: the agent runs in the checkout's persistent container as the runner user's ids " \
        "— no OS user, no sudoers edge, no engine of its own (the container is the boundary)"

      # @param user [String] the role's job identity name — kept for the
      #   frame, the record and status; no user of that name is made
      # @param runner_user [String] the host rule's runner user (RunnerUser),
      #   whose ids the container's user carries
      # @param executor [#run, #quiet?, #capture] admin CLI seam
      # @param ui [Ui] where the convergence is told (JobIdentity)
      # @param data_root [String] the host's data root (DataRoot::LINUX_ROOT)
      # @param systemd_dir [String] where unit drop-ins land
      sig do
        params(
          user: String, ui: Ui,
          runner_user: String,
          executor: T.untyped,
          data_root: String,
          systemd_dir: String,
        ).void
      end
      def initialize(user:, ui:, runner_user: RunnerUser::DEFAULT_NAME,
                     executor: Executor.new,
                     data_root: DataRoot::LINUX_ROOT, systemd_dir: SYSTEMD_DIR)
        # No brew and no tap: the identity reads no prefix on the host, so
        # there is no lock dir to share and no trust to establish — and no
        # owner is ever asked for (JobIdentity consults owner_of only
        # behind a brew executable), so Linux's default stands.
        super(user: user, ui: ui, runner_user: runner_user, executor: executor, data_root: data_root,
          systemd_dir: systemd_dir, brew_executable: nil, tap: nil)
      end

      # Converge what the container writes through: the runner user in the
      # data root's group, and the root's cooperative shape. No user, no
      # sudoers edge, no brew locks, no tap trust.
      #
      # @return [void]
      # @raise [StepFailedError] when an admin command fails
      # @raise [DataRootNotSharedError] when the root is not shared with the group
      sig { override.void }
      def converge!
        ensure_group!
        ensure_data_root!
      end

      # Nothing to converge: the fact is said, so the operator reads at
      # register time what `dev runner status` will print.
      #
      # @param cpus [Integer, nil] unused — the container is sized by the engine step
      # @param memory_gib [Integer, nil] unused
      # @param disk_gib [Integer, nil] unused
      # @return [void]
      sig { override.params(cpus: T.nilable(Integer), memory_gib: T.nilable(Integer), disk_gib: T.nilable(Integer)).void }
      def ensure_engine!(cpus: nil, memory_gib: nil, disk_gib: nil)
        @ui.note(engine_fact)
      end

      # The service env: the spawn in place of the user — the dispatcher
      # reads AGENT_SPAWN_ENV=CONTAINER_SPAWN and execs into the checkout's
      # container; AGENT_USER_ENV is absent, since nothing on the host
      # answers to the name.
      #
      # @param slot [Integer] 1-based
      # @return [Hash{String => String}]
      sig { override.params(slot: Integer).returns(T::Hash[String, String]) }
      def service_env(slot)
        { AGENT_SPAWN_ENV => CONTAINER_SPAWN, AGENT_GROUP_ENV => DataRoot::GROUP, RUNNER_SLOT_ENV => slot.to_s }
      end

      # @return [Boolean] false — the container is the identity; no user on the host is
      sig { override.returns(T::Boolean) }
      def os_user?
        false
      end

      # @return [Array<String>] the runner user alone: the container carries its ids
      sig { override.returns(T::Array[String]) }
      def group_members
        [@runner_user]
      end

      # @return [Boolean] true by construction — the container the job's `dev up` keeps is the engine
      sig { override.returns(T::Boolean) }
      def engine_converged?
        true
      end

      # @return [String]
      sig { override.returns(String) }
      def engine_fact
        IN_CONTAINER_FACT
      end
    end
  end
end

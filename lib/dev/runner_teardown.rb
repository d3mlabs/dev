# typed: strict
# frozen_string_literal: true

require "etc"
require "fileutils"

require "dev/disk_usage"
require "dev/lifecycle/byte_size"
require "dev/runner_discovery"
require "dev/runner_setup"
require "dev/runner_work_tree"
require "dev/slot_registration"
require "dev/ui"

module Dev
  # The exact inverse of RunnerSetup: removes one of this host's runner
  # enrollments — its service, its GitHub registration, the files that
  # make the dir an enrollment (RunnerSetup::ENROLLMENT_FILES, the
  # registration record) and the slot's `_work` tree (RunnerWorkTree) —
  # leaving the runner binaries in place so the dir is an unconfigured
  # download a later `register --dir` can reuse, and its _diag logs stay
  # readable. The `_work` tree goes last and loudly: what the family
  # keeps there (a build host's build cache, another role's scratch) and
  # its size are said before it is removed, whatever answered the
  # question (dev#1061); re-enrolling warm — the tree kept — is
  # `register --dir <the same dir>`, never unregister then register.
  #
  # Order matters and is the runner's own rule: config.sh refuses to
  # deregister while the service unit is installed ("Uninstall service
  # first"), so the service goes first; the remove token is minted at the
  # enrollment's *own* scope (read from its .runner record), never at a
  # target scope; and a registration the server no longer has — the state
  # `config.sh --replace` leaves an older dir in — counts as removed, not
  # as a failure (RunnerSetup.remove_registration, the shared seam).
  #
  # Which enrollments go is the caller's: `unregister` resolves a family
  # id or a dir through RunnerDiscovery#resolve, register hands over the
  # ones it supersedes. Nothing here reads a path or an id.
  #
  # Same CLI boundary as RunnerSetup (an injectable Executor over gh /
  # svc.sh / config.sh) and the same svc.sh OS split. An enrollment that
  # belongs to another user (the Linux runner user) is
  # deregistered as that user — `config.sh remove` and the file removal
  # through `sudo -u` — while the unit stays root's and the token the
  # operator's, as in RunnerSetup. Ownership of a `_work` tree is per
  # file, not per tree: a build that ran in a container leaves files
  # under another uid, which the owner's `rm -rf` stops on, so a tree
  # holding any file not the owner's is removed as root
  # (#remove_work_tree).
  class RunnerTeardown
    extend T::Sig

    # A RuntimeError so the CLI boundary prints the message and exits 1
    # (every failure here is the operator's to act on, not a dev bug).
    class Error < RuntimeError; end

    # A step the runner's own scripts refused (svc.sh, config.sh, token
    # minting) for a reason other than the registration being gone. The
    # enrollment is left as it was at that step.
    class TeardownFailedError < Error; end

    # `rm -rf` as root: what removes a tree whose files are not all one
    # owner's. Interactive sudo is fine here, as it is for svc.sh.
    ROOT_RM = T.let(["sudo", "rm", "-rf"].freeze, T::Array[String])

    class << self
      extend T::Sig

      # The `find` that prints the first path under a tree not owned by
      # `owner`, and nothing when every file is the owner's — the per-file
      # ownership read RunnerTeardown and `dev runner status`'s orphan
      # remedy share.
      #
      # @param path [String] the tree
      # @param owner [String] the user every file should belong to
      # @return [Array<String>]
      sig { params(path: String, owner: String).returns(T::Array[String]) }
      def foreign_files_argv(path, owner)
        ["find", path, "-not", "-user", owner, "-print", "-quit"]
      end
    end

    # @param executor [#capture, #system] CLI boundary (default: the real
    #   one; injectable for tests)
    # @param host_platform [String] actions-runner platform slug; drives the
    #   svc.sh sudo split (systemd vs LaunchAgent)
    # @param current_user [String] the invoking user; an enrollment owned
    #   by anyone else is deregistered as its owner
    sig { params(executor: T.untyped, host_platform: String, current_user: String).void }
    def initialize(executor: RunnerSetup::Executor.new, host_platform: RunnerSetup.detect_host_platform,
                   current_user: T.must(Etc.getpwuid(Process.uid)).name)
      @exec = executor
      @host_platform = host_platform
      @current_user = current_user
    end

    # Remove the enrollment: stop and uninstall its service when one is
    # installed, deregister it at its own scope, clear the enrollment
    # files, then remove the `_work` tree — framed as the enrollment on
    # the Ui: the service a step (svc.sh owns the terminal), the
    # deregistration and the removal spins (captured; the removal's name
    # says what goes and its size), and one closing note saying what
    # happened. The tree goes last so a deregistration that is refused
    # leaves it in place with the enrollment.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @param ui [Ui]
    # @return [void]
    # @raise [TeardownFailedError] when a step is refused; the enrollment
    #   is left at that step
    sig { params(enrollment: Dev::RunnerDiscovery::Enrollment, ui: Ui).void }
    def teardown!(enrollment, ui:)
      # What the tree holds is read from the record, which the
      # deregistration clears: known before anything goes.
      work = RunnerWorkTree.new(runner_dir: enrollment.dir, build_host: build_host?(enrollment))
      ui.frame("Unregistering #{enrollment.name} from #{enrollment.scope} (#{enrollment.display_dir})") do
        service = enrollment.service_installed ? uninstall_service(enrollment.dir, ui) : "no service installed"
        registration = deregister(enrollment, ui)
        removed = remove_work_tree(enrollment, work, ui)
        ui.note("{{v}} #{service}, #{registration}, enrollment files cleared, #{removed}; binaries left in place")
      end
    end

    private

    # svc.sh stop then uninstall, in the dir.
    #
    # @param dir [String]
    # @param ui [Ui]
    # @return [String] what happened, for the closing note
    # @raise [TeardownFailedError] when svc.sh refuses
    sig { params(dir: String, ui: Ui).returns(String) }
    def uninstall_service(dir, ui)
      ui.step("Stopping + uninstalling the runner service") do
        %w[stop uninstall].each do |action|
          argv = RunnerSetup.service_argv(action, host_platform: @host_platform)
          next if @exec.system(*argv, chdir: dir)

          raise TeardownFailedError, "svc.sh #{action} failed in #{dir}"
        end
      end
      "service stopped and uninstalled"
    end

    # Deregister at the enrollment's own scope and clear the enrollment
    # files — RunnerSetup's deregistration seam, so register's re-enrollment
    # and unregister agree on what "gone from the server" means — then
    # the registration record (SlotRegistration), which register leaves
    # for its own rewrite but is stale once nothing is enrolled.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @param ui [Ui]
    # @return [String] what happened, for the closing note
    # @raise [TeardownFailedError] when the token can't be minted or
    #   config.sh fails for a reason other than a gone registration
    sig { params(enrollment: Dev::RunnerDiscovery::Enrollment, ui: Ui).returns(String) }
    def deregister(enrollment, ui)
      as_user = owner_unless_me(enrollment)
      outcome = RunnerSetup.remove_registration(enrollment.dir, enrollment.scope, executor: @exec, ui: ui, as_user: as_user)
      RunnerSetup.remove_files([SlotRegistration::FILE], dir: enrollment.dir, executor: @exec, as_user: as_user)
      outcome
    rescue RunnerSetup::Error => e
      raise TeardownFailedError, e.message
    end

    # Remove the slot's `_work` tree, saying first what the family keeps
    # there and how big it is — a spin named for it, so `--yes` silences
    # nothing. Sized as the dir's owner, like every other read of it;
    # removed as the owner too, unless the tree holds a file of another
    # owner (#foreign_files?) — a build that ran in a container writes as
    # another uid — in which case as root, since ownership is per file
    # and the owner's `rm -rf` stops at the first such file. The
    # removal's verdict is the readback: a tree still there afterwards is
    # the failure, named for the operator's own hands.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @param work [Dev::RunnerWorkTree] the slot's tree
    # @param ui [Ui]
    # @return [String] what happened, for the closing note
    # @raise [TeardownFailedError] when the tree is still there after the removal
    sig { params(enrollment: Dev::RunnerDiscovery::Enrollment, work: RunnerWorkTree, ui: Ui).returns(String) }
    def remove_work_tree(enrollment, work, ui)
      return "no #{RunnerWorkTree::DIR_NAME} tree" unless work.exist?

      as_user = owner_unless_me(enrollment)
      size = size_of(work.path, as_user)
      foreign = foreign_files?(work.path, enrollment.owner, as_user)
      how = foreign ? ", files of another owner in it: as root" : ""
      ui.spin("Removing #{enrollment.display_dir}/#{RunnerWorkTree::DIR_NAME}: #{work.holds} (#{size}#{how})") do
        if foreign
          @exec.system(*ROOT_RM, work.path)
        elsif as_user
          @exec.system(*RunnerSetup.as_user_argv(as_user, ["rm", "-rf", work.path]))
        else
          FileUtils.rm_rf(work.path)
        end
        raise TeardownFailedError, "#{work.path} is still there after the removal — remove it by hand" if work.exist?
      end
      "#{RunnerWorkTree::DIR_NAME} removed (#{size})"
    end

    # Whether the tree holds anything the owner does not own, asked of
    # `find` as the owner (FOREIGN_FILES_ARGV): any path printed is one,
    # and a find that could not walk the tree — a subtree the owner
    # cannot read is one it cannot remove either — counts as finding one.
    #
    # @param path [String] the tree
    # @param owner [String] the enrollment's owner
    # @param as_user [String, nil] the owner when not the operator
    # @return [Boolean]
    sig { params(path: String, owner: String, as_user: T.nilable(String)).returns(T::Boolean) }
    def foreign_files?(path, owner, as_user)
      out, _err, ok = @exec.capture(*RunnerSetup.as_user_argv(as_user, self.class.foreign_files_argv(path, owner)))
      !ok || !out.to_s.strip.empty?
    end

    # Whether the slot is a build host's — the family whose `_work` is
    # the build cache. Read offline from what the dir records: the
    # registration record (a run naming no `--role` enrolled a build
    # host); for a slot from before the record was kept, the `.runner`
    # pool — a build host registers into none (RunnerRole.for_slot's
    # rule), while a lane of a declared role at a repo does too, which
    # only the record tells apart.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @return [Boolean]
    sig { params(enrollment: Dev::RunnerDiscovery::Enrollment).returns(T::Boolean) }
    def build_host?(enrollment)
      registration = SlotRegistration.read(enrollment.dir)
      return registration.build_host? if registration

      enrollment.pool == RunnerDiscovery::DEFAULT_POOL
    end

    # The tree's size as a report reads it (`3.0 GiB`), asked of du as
    # the dir's owner; "size unknown" when du could not say — the tree is
    # removed all the same, the size being the message's, not the act's.
    #
    # @param path [String] the tree
    # @param as_user [String, nil] the owner when not the operator
    # @return [String]
    sig { params(path: String, as_user: T.nilable(String)).returns(String) }
    def size_of(path, as_user)
      out, _err, ok = @exec.capture(*RunnerSetup.as_user_argv(as_user, [*DiskUsage::SIZE_ARGV, path]))
      bytes = ok ? DiskUsage.parse_size(out) : nil
      bytes ? Lifecycle::ByteSize.new(bytes: bytes).approximate : "size unknown"
    end

    # The enrollment's owner when the files are not the operator's own to
    # touch; nil when they are.
    #
    # @param enrollment [Dev::RunnerDiscovery::Enrollment]
    # @return [String, nil]
    sig { params(enrollment: Dev::RunnerDiscovery::Enrollment).returns(T.nilable(String)) }
    def owner_unless_me(enrollment)
      enrollment.owner == @current_user ? nil : enrollment.owner
    end
  end
end

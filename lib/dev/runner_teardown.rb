# typed: strict
# frozen_string_literal: true

require "etc"
require "fileutils"

require "dev/disk_usage"
require "dev/lifecycle/byte_size"
require "dev/runner_discovery"
require "dev/runner_slots"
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
  # Enrollments are named the way an operator would: by scope when one
  # local enrollment — or this host's slots there — serves it,
  # or by dir (absolute or `~`-relative), which is always one slot. Both come
  # from RunnerDiscovery and nothing else, so resolution works offline
  # (shell completion rides on it).
  #
  # Same CLI boundary as RunnerSetup (an injectable Executor over gh /
  # svc.sh / config.sh) and the same svc.sh OS split. An enrollment that
  # belongs to another user (the Linux runner user) is
  # deregistered as that user — `config.sh remove` and the file removal
  # through `sudo -u` — while the unit stays root's and the token the
  # operator's, as in RunnerSetup.
  class RunnerTeardown
    extend T::Sig

    # A RuntimeError so the CLI boundary prints the message and exits 1
    # (every failure here is the operator's to act on, not a dev bug).
    class Error < RuntimeError; end

    # A scope several local enrollments serve: naming it does not name an
    # enrollment. The message lists the dirs, which do.
    class AmbiguousEnrollmentError < Error; end

    # Nothing on this host is enrolled under that scope or lives in that
    # dir.
    class NoSuchEnrollmentError < Error; end

    # A step the runner's own scripts refused (svc.sh, config.sh, token
    # minting) for a reason other than the registration being gone. The
    # enrollment is left as it was at that step.
    class TeardownFailedError < Error; end

    # @param discovery [Dev::RunnerDiscovery] this host's enrollments
    # @param executor [#capture, #system] CLI boundary (default: the real
    #   one; injectable for tests)
    # @param host_platform [String] actions-runner platform slug; drives the
    #   svc.sh sudo split (systemd vs LaunchAgent)
    # @param home [String] what a leading `~` in a dir reference expands to
    # @param current_user [String] the invoking user; an enrollment owned
    #   by anyone else is deregistered as its owner
    sig do
      params(
        discovery: Dev::RunnerDiscovery,
        executor: T.untyped,
        host_platform: String,
        home: String,
        current_user: String,
      ).void
    end
    def initialize(discovery: Dev::RunnerDiscovery.new, executor: RunnerSetup::Executor.new,
                   host_platform: RunnerSetup.detect_host_platform, home: Dir.home,
                   current_user: T.must(Etc.getpwuid(Process.uid)).name)
      @discovery = discovery
      @exec = executor
      @host_platform = host_platform
      @home = home
      @current_user = current_user
    end

    # The enrollments a command-line reference names, in slot order. A
    # reference starting with `/` or `~` is a dir — always exactly one
    # enrollment. Anything else is a scope ("owner/repo" or "owner"): one
    # enrollment, or every slot this host has there (the
    # enrollments sharing a base name, each slot once) — a host serving a
    # scope with three slots is unregistered from it as a whole, the way
    # register enrolled it. Several enrollments at a scope that are *not*
    # one set of slots (two dirs under one name, say — what `--replace`
    # leaves behind) name nothing by scope.
    #
    # @param reference [String]
    # @return [Array<Dev::RunnerDiscovery::Enrollment>]
    # @raise [AmbiguousEnrollmentError] when the scope's enrollments are not one set of slots
    # @raise [NoSuchEnrollmentError] when nothing matches
    sig { params(reference: String).returns(T::Array[Dev::RunnerDiscovery::Enrollment]) }
    def resolve_all(reference)
      return [resolve_dir(reference)] if reference.start_with?("/", "~")

      matches = @discovery.enrollments_for(reference)
      raise NoSuchEnrollmentError, "no enrollment on this host serves #{reference}" if matches.empty?

      naming = RunnerSlots.new(base: RunnerSlots.base_of(T.must(matches.first).name), dir: T.must(matches.first).dir)
      slots = matches.map { |enrollment| naming.slot_of(enrollment.name) }
      if slots.any?(&:nil?) || slots.uniq.length != slots.length
        raise AmbiguousEnrollmentError,
          "#{matches.length} enrollments on this host serve #{reference} — name the dir instead: " \
            "#{matches.map(&:display_dir).join(", ")}"
      end

      matches.sort_by { |enrollment| T.must(naming.slot_of(enrollment.name)) }
    end

    # The one enrollment a reference names: resolve_all for a reference
    # that is a dir, or a scope one enrollment serves.
    #
    # @param reference [String]
    # @return [Dev::RunnerDiscovery::Enrollment]
    # @raise [AmbiguousEnrollmentError] when the scope has several enrollments
    # @raise [NoSuchEnrollmentError] when nothing matches
    sig { params(reference: String).returns(Dev::RunnerDiscovery::Enrollment) }
    def resolve(reference)
      matches = resolve_all(reference)
      if matches.length > 1
        raise AmbiguousEnrollmentError,
          "#{matches.length} slots on this host serve #{reference} — name the dir instead: " \
            "#{matches.map(&:display_dir).join(", ")}"
      end

      T.must(matches.first)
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

    # @param reference [String] an absolute or `~`-relative dir
    # @return [Dev::RunnerDiscovery::Enrollment]
    # @raise [NoSuchEnrollmentError] when no enrollment lives there
    sig { params(reference: String).returns(Dev::RunnerDiscovery::Enrollment) }
    def resolve_dir(reference)
      # File.expand_path reads `~` from $HOME; the discovery's home is the
      # one that counts (and the one tests redirect).
      dir = reference.start_with?("~") ? File.join(@home, reference.delete_prefix("~")) : reference
      dir = File.expand_path(dir).chomp("/")
      enrollment = @discovery.enrollments.find { |candidate| candidate.dir == dir }
      enrollment || raise(NoSuchEnrollmentError, "no enrollment lives in #{reference}")
    end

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
    # nothing. Sized and removed as the dir's owner, like every other
    # write to it. The removal's verdict is the readback: a tree still
    # there afterwards is the failure, named for the operator's own hands.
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
      ui.spin("Removing #{enrollment.display_dir}/#{RunnerWorkTree::DIR_NAME}: #{work.holds} (#{size})") do
        if as_user
          @exec.system(*RunnerSetup.as_user_argv(as_user, ["rm", "-rf", work.path]))
        else
          FileUtils.rm_rf(work.path)
        end
        raise TeardownFailedError, "#{work.path} is still there after the removal — remove it by hand" if work.exist?
      end
      "#{RunnerWorkTree::DIR_NAME} removed (#{size})"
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

# typed: strict
# frozen_string_literal: true

require "etc"
require "json"

require "dev/runner_family/id"
require "dev/runner_role"
require "dev/runner_slots"
require "dev/slot_registration"

module Dev
  # This machine's runner enrollments, inspected — never recorded: the
  # actions-runner install dirs under $HOME (suffixless or
  # `-<suffix>`-suffixed, see DIR_GLOBS) are the only local state, and each
  # configured dir's .runner file (written by config.sh) names the
  # enrollment's scope, runner name, registration id and runner group. Labels are
  # deliberately NOT here — GitHub is their single home; Dev::RunnerRegistry
  # reads them. Offline by construction, so register and status can find
  # this host's enrollments without the network.
  #
  # Every enrollment has a **slot id** here (RunnerFamily::Id, #id_of):
  # its scope and pool from `.runner`, its role from the registration
  # record beside it (SlotRegistration#role_name; the pool's name for a
  # slot in a group with no record, the build host for one in none), its
  # ordinal from its name. An id or any prefix of one selects enrollments
  # (#matching); a command-line reference — an id, a prefix, or a dir for
  # a dir nothing names — resolves here (#resolve), offline, for
  # `unregister` and the completions; nothing above discovery reads a
  # path.
  #
  # A runner dir holding the binaries and no `.runner` is a download, not
  # an enrollment — what `unregister` leaves for the next `register
  # --dir`, and what `register` has mid-flight before config.sh writes
  # the record. One that no enrolled family names as a slot of its own
  # (RunnerSlots.sibling_dirs?) is an orphan (#orphans): status reports
  # it with its size and the dir to delete (dev#1061).
  #
  # On a Linux host the enrollments live under the runner user's home, not
  # the operator's; `also_under` widens the scan to it. Each
  # enrollment knows its owner — the user whose dir it is, which is the
  # user its service runs as — so register can tell an enrollment running
  # as the wrong identity.
  class RunnerDiscovery
    extend T::Sig

    # A reference (#resolve) names nothing this host can act on. A
    # RuntimeError so the CLI boundary prints the message and exits 1.
    class Error < RuntimeError; end

    # A slot id several local enrollments share (two dirs under one name,
    # what `config.sh --replace` leaves behind): naming it does not name
    # one enrollment. The message lists the dirs, which do.
    class AmbiguousEnrollmentError < Error; end

    # Nothing on this host is enrolled under that id or lives in that
    # dir.
    class NoSuchEnrollmentError < Error; end

    # One local enrollment: where it lives and what its .runner records.
    class Enrollment < T::Struct
      extend T::Sig

      # Absolute install dir. Its name is history (register defaults it from
      # the first label at enrollment time) — never identity; the .runner
      # record inside is what binds it to a scope.
      const :dir, String

      # "owner/repo" (repo scope) or "owner" (org scope).
      const :scope, String

      # The runner's GitHub-side name (.runner agentName).
      const :name, String

      # The registration's id (.runner agentId) — GitHub's `Runner#id` for
      # the registration config.sh made in this dir. Names are reused
      # (another host with the same hostname, after this registration was
      # lost), ids are not: this is what tells this host's own
      # registration from a look-alike under the same name.
      const :agent_id, Integer

      # Whether svc.sh has installed this enrollment's service: its
      # `.service` marker (the unit name) exists in the dir. The unit is
      # named from scope and runner name, not from the dir — so two dirs
      # enrolled for one scope under one name contend for one unit, and
      # which dir owns it is this fact.
      const :service_installed, T::Boolean

      # The dir as a human types it: `~`-relative when under home, else
      # absolute. What unregister completes and register's remedy prints.
      const :display_dir, String

      # The user whose dir this is — the one its service runs as.
      const :owner, String

      # The runner group the registration joined (.runner `poolName`;
      # GitHub's Default when the record names none, as every repo-scoped
      # registration does). With the id, the record's own account of what
      # this enrollment is: what tells its family (RunnerRole) once GitHub
      # has lost the runner and its labels with it. Never read from the
      # dir's name or the runner's.
      const :pool, String
    end

    # A runner dir nothing is enrolled in: the binaries are there, no
    # `.runner` is, and no enrollment on the host names it as a slot of
    # its family.
    class OrphanedDir < T::Struct
      # Absolute dir.
      const :dir, String

      # The dir as a human types it (Enrollment#display_dir's rule).
      const :display_dir, String

      # The user whose dir it is — whose hands delete it.
      const :owner, String
    end

    # GitHub's default runner group, what a record naming no pool is in.
    DEFAULT_POOL = T.let("Default", String)

    # The runner's entry script: what a download leaves in a dir, beside
    # svc.sh and the binaries, and what RunnerSetup checks before
    # downloading again.
    BINARIES = "config.sh"

    # The name every runner install dir starts with.
    DIR_STEM = T.let("actions-runner", String)

    # The dir names a runner install may have under home: the suffixless
    # name a hand-run `config.sh` leaves (GitHub's own instructions) and
    # the `-<suffix>` register derives (RunnerRole#dir_suffix). Both are enrollments when
    # configured.
    DIR_GLOBS = T.let([DIR_STEM, "#{DIR_STEM}-*"].freeze, T::Array[String])

    # @param home [String] the home dir to scan (injectable for tests); the
    #   one display dirs are relative to
    # @param homes [Array<String>] every home to scan (home included)
    sig { params(home: String, homes: T::Array[String]).void }
    def initialize(home: Dir.home, homes: [home])
      @home = home
      @homes = homes
    end

    # The same discovery, also scanning another user's home.
    #
    # @param home [String] the other home
    # @return [RunnerDiscovery]
    sig { params(home: String).returns(RunnerDiscovery) }
    def also_under(home)
      RunnerDiscovery.new(home: @home, homes: (@homes + [home]).uniq)
    end

    # Every configured enrollment on this host, in dir order per home.
    # Unconfigured dirs (downloaded but never registered, or garbage) are
    # silently skipped — they are not enrollments.
    #
    # @return [Array<Enrollment>]
    sig { returns(T::Array[Enrollment]) }
    def enrollments
      @homes.flat_map do |home|
        runner_dirs(home).filter_map { |dir| self.class.read(dir, home: @home) }
      end
    end

    # Every orphaned runner dir on this host, in dir order per home: a
    # download (BINARIES present, `.runner` absent) that no enrollment
    # names as a slot of its family. A further slot's dir mid-`register`
    # — or kept for the next `--slots N` — sits beside an enrolled slot
    # of the same stem and is not one; a dir with a `.runner` nothing
    # reads is garbage, not a download, and is not one either.
    #
    # @return [Array<OrphanedDir>]
    sig { returns(T::Array[OrphanedDir]) }
    def orphans
      enrolled = enrollments.map(&:dir)
      @homes.flat_map do |home|
        runner_dirs(home).select { |dir| self.class.download?(dir) && enrolled.none? { |slot| RunnerSlots.sibling_dirs?(slot, dir) } }
          .map { |dir| OrphanedDir.new(dir: dir, display_dir: self.class.display_dir(dir, @home), owner: self.class.owner(dir)) }
      end
    end

    # The slot id of an enrollment, read offline: the `.runner` record's
    # scope and pool (the group an org slot was registered into; a repo
    # slot has none), the role the registration record beside it names
    # — the pool's name for a slot in a group that keeps no record, the
    # build host for one in no group — and the ordinal its name carries.
    # `dev runner status`, which asks GitHub, reads the group the slot
    # sits in today; a slot `register` moved between groups after
    # config.sh wrote its record reads under the recorded one here.
    #
    # @param enrollment [Enrollment]
    # @return [RunnerFamily::Id] a slot id
    sig { params(enrollment: Enrollment).returns(RunnerFamily::Id) }
    def id_of(enrollment)
      registration = SlotRegistration.read(enrollment.dir)
      role = if registration
        registration.role_name
      else
        enrollment.pool == DEFAULT_POOL ? RunnerRole::BUILD_HOST_NAME : enrollment.pool
      end
      RunnerFamily::Id.new(
        scope: enrollment.scope,
        group: enrollment.scope.include?("/") ? nil : enrollment.pool,
        role: role,
        slot: RunnerSlots.number_of(enrollment.name),
      )
    end

    # Every enrollment with its slot id, in discovery order.
    #
    # @return [Hash{Enrollment => RunnerFamily::Id}]
    sig { returns(T::Hash[Enrollment, RunnerFamily::Id]) }
    def ids
      enrollments.to_h { |enrollment| [enrollment, id_of(enrollment)] }
    end

    # The enrollments an id selects: every slot whose id the given one
    # covers (RunnerFamily::Id#covers?) — a scope's, a group's, a
    # family's, or the one slot — family by family, slot order within.
    # Two dirs enrolled under one name (what `config.sh --replace` leaves
    # behind) share a slot id and are both selected; a caller acting on
    # one slot refuses that plurality itself.
    #
    # @param id [RunnerFamily::Id] an id or a prefix of one
    # @return [Array<Enrollment>]
    sig { params(id: RunnerFamily::Id).returns(T::Array[Enrollment]) }
    def matching(id)
      ids.select { |_enrollment, slot_id| id.covers?(slot_id) }
        .sort_by { |enrollment, slot_id| [slot_id.family.to_s, T.must(slot_id.slot), enrollment.dir] }
        .map { |enrollment, _slot_id| enrollment }
    end

    # The enrollments a command-line reference names, family by family
    # and in slot order within. A reference starting with `/` or `~` is a
    # dir — always exactly one enrollment, for a dir nothing names.
    # Anything else is a family id or a prefix of one: every slot it
    # covers (#matching) — a family with three slots as a whole, the way
    # register enrolled it; an org or a group, every family under it. A
    # slot id two dirs answer to (what `config.sh --replace` leaves
    # behind) names nothing: the dir does.
    #
    # @param reference [String] an id, a prefix, or a dir
    # @return [Array<Enrollment>] never empty
    # @raise [RunnerFamily::Id::MalformedIdError] a reference that is neither a dir nor an id
    # @raise [AmbiguousEnrollmentError] when a slot id names several dirs
    # @raise [NoSuchEnrollmentError] when nothing matches
    sig { params(reference: String).returns(T::Array[Enrollment]) }
    def resolve(reference)
      return [resolve_dir(reference)] if reference.start_with?("/", "~")

      id = RunnerFamily::Id.parse(reference)
      matches = matching(id)
      if matches.empty?
        families = ids.values.map { |slot_id| slot_id.family.to_s }.uniq
        has = families.empty? ? "this host has no enrollment" : "this host has #{families.join(", ")}"
        raise NoSuchEnrollmentError, "no slot on this host matches #{id} (#{has})"
      end
      if id.slot? && matches.length > 1
        raise AmbiguousEnrollmentError,
          "#{matches.length} dirs on this host hold slot #{id} — name the dir instead: #{matches.map(&:display_dir).join(", ")}"
      end

      matches
    end

    # The enrollment in one dir the operator named (`--dir`, resolved by
    # the setup to the enrollment owner's home), whatever home it is
    # under; nil when the dir is not configured. Displayed relative to
    # this discovery's home.
    #
    # @param dir [String] a runner install dir
    # @return [Enrollment, nil]
    sig { params(dir: String).returns(T.nilable(Enrollment)) }
    def at(dir)
      self.class.read(File.expand_path(dir), home: @home)
    end

    # Every local enrollment serving a scope, in dir order. More than one
    # is the broken state `config.sh --replace` leaves behind (the newest
    # dir holds the registration, an older one the service unit); the
    # callers that can act on plurality — unregister's resolution,
    # register's detection — read this, not for_scope.
    #
    # @param scope [String] "owner/repo" or "owner"
    # @return [Array<Enrollment>]
    sig { params(scope: String).returns(T::Array[Enrollment]) }
    def enrollments_for(scope)
      enrollments.select { |enrollment| enrollment.scope == scope }
    end

    # The one enrollment serving a scope, when exactly one does. The
    # lookup spans every runner dir because dir names drift from labels
    # over a box's life (e.g. an org enrollment living in a repo-named dir
    # from its pre-org history) — matching on the .runner record is what
    # makes re-registration self-healing instead of a duplicate
    # enrollment. nil when none serves the scope and also when several do:
    # plurality is not for this lookup to resolve by picking a winner (the
    # amend path would amend one and leave the other), so callers settle
    # it through enrollments_for first.
    #
    # @param scope [String] "owner/repo" or "owner"
    # @return [Enrollment, nil]
    sig { params(scope: String).returns(T.nilable(Enrollment)) }
    def for_scope(scope)
      matches = enrollments_for(scope)
      matches.length == 1 ? matches.fetch(0) : nil
    end

    private

    # @param reference [String] an absolute or `~`-relative dir
    # @return [Enrollment]
    # @raise [NoSuchEnrollmentError] when no enrollment lives there
    sig { params(reference: String).returns(Enrollment) }
    def resolve_dir(reference)
      # File.expand_path reads `~` from $HOME; this discovery's home is the
      # one that counts (and the one tests redirect).
      dir = reference.start_with?("~") ? File.join(@home, reference.delete_prefix("~")) : reference
      dir = File.expand_path(dir).chomp("/")
      enrollment = enrollments.find { |candidate| candidate.dir == dir }
      enrollment || raise(NoSuchEnrollmentError, "no enrollment lives in #{reference}")
    end

    # The runner install dirs under a home, sorted.
    #
    # @param home [String]
    # @return [Array<String>]
    sig { params(home: String).returns(T::Array[String]) }
    def runner_dirs(home)
      DIR_GLOBS.flat_map { |pattern| Dir.glob(File.join(home, pattern)) }.sort
    end

    class << self
      extend T::Sig

      # Whether a dir holds the runner binaries and no `.runner`: a
      # download, configured by nothing.
      #
      # @param dir [String] a runner install dir
      # @return [Boolean]
      sig { params(dir: String).returns(T::Boolean) }
      def download?(dir)
        File.executable?(File.join(dir, BINARIES)) && !File.exist?(File.join(dir, ".runner"))
      end

      # Parse a runner dir's .runner record. config.sh writes the file with
      # a UTF-8 BOM, so read with "bom|utf-8" or JSON.parse chokes on the
      # first byte. nil when absent or unreadable — an unconfigured dir —
      # and when the record names no registration id: config.sh always
      # writes one, so a record without it is not config.sh's.
      #
      # @param dir [String] a runner install dir
      # @param home [String] the home the display dir is relative to
      # @return [Enrollment, nil]
      sig { params(dir: String, home: String).returns(T.nilable(Enrollment)) }
      def read(dir, home: Dir.home)
        raw = File.read(File.join(dir, ".runner"), encoding: "bom|utf-8")
        record = JSON.parse(raw)
        url = record["gitHubUrl"].to_s
        scope = url.sub(%r{\Ahttps://github\.com/}, "").chomp("/")
        name = record["agentName"].to_s
        agent_id = record["agentId"]
        return nil if scope.empty? || scope == url || name.empty? || !agent_id.is_a?(Integer)

        Enrollment.new(
          dir: dir,
          scope: scope,
          name: name,
          agent_id: agent_id,
          service_installed: File.exist?(File.join(dir, ".service")),
          display_dir: display_dir(dir, home),
          owner: owner(dir),
          pool: record["poolName"].to_s.empty? ? DEFAULT_POOL : record["poolName"].to_s,
        )
      rescue JSON::ParserError, Errno::ENOENT
        nil
      end

      # The dir's owner by name; the uid when it has no passwd entry.
      #
      # @param dir [String]
      # @return [String]
      sig { params(dir: String).returns(String) }
      def owner(dir)
        uid = File.stat(dir).uid
        Etc.getpwuid(uid)&.name || uid.to_s
      end

      # `~/<rest>` for a dir under home, the dir itself otherwise.
      #
      # @param dir [String]
      # @param home [String]
      # @return [String]
      sig { params(dir: String, home: String).returns(String) }
      def display_dir(dir, home)
        prefix = "#{home.chomp("/")}/"
        dir.start_with?(prefix) ? "~/#{dir.delete_prefix(prefix)}" : dir
      end
    end
  end
end

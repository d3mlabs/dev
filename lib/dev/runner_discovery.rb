# typed: strict
# frozen_string_literal: true

require "etc"
require "json"

require "dev/runner_slots"
require "dev/runner_work_tree"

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
  # A runner dir holding the binaries and no `.runner` is a download, not
  # an enrollment — what `unregister` leaves for the next `register
  # --dir`, and what `register` has mid-flight before config.sh writes
  # the record. One that no enrolled family names as a slot of its own
  # (RunnerSlots.sibling_dirs?) is an orphan (#orphans): status reports
  # it with its size and the dir to delete (dev#1061).
  #
  # On a Linux host the enrollments live under the runner user's home, not
  # the operator's; `also_under` widens the scan to it, and a dir there
  # displays `~<user>`-relative (`~runner/actions-runner-snappy`) so the
  # home says whose enrollment it is — `~/` is the operator's alone
  # (dev#1065). Each enrollment knows its owner — the user whose dir it
  # is, which is the user its service runs as — so register can tell an
  # enrollment running as the wrong identity.
  class RunnerDiscovery
    extend T::Sig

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

      # The dir as a human types it: `~`-relative under the operator's
      # home, `~<user>`-relative under another scanned user's, else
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

      # The repo its `_work` last served, `owner/repo`
      # (RunnerWorkTree.checkout_of); nil when the tree holds no checkout.
      const :checkout, T.nilable(String)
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

    # @param home [String] the operator's home dir to scan (injectable for
    #   tests); the one display dirs are `~`-relative to
    # @param others [Hash{String => String}] other users' homes also
    #   scanned, by user name — each displayed `~<user>`-relative
    sig { params(home: String, others: T::Hash[String, String]).void }
    def initialize(home: Dir.home, others: {})
      @home = home
      @others = others
    end

    # The same discovery, also scanning another user's home.
    #
    # @param home [String] the other home
    # @param user [String] whose it is — the `~<user>` its dirs display under
    # @return [RunnerDiscovery]
    sig { params(home: String, user: String).returns(RunnerDiscovery) }
    def also_under(home, user:)
      RunnerDiscovery.new(home: @home, others: @others.merge(user => home))
    end

    # Every configured enrollment on this host, in dir order per home.
    # Unconfigured dirs (downloaded but never registered, or garbage) are
    # silently skipped — they are not enrollments.
    #
    # @return [Array<Enrollment>]
    sig { returns(T::Array[Enrollment]) }
    def enrollments
      homes.flat_map do |home|
        runner_dirs(home).filter_map { |dir| read(dir) }
      end
    end

    # Every orphaned runner dir on this host, in dir order per home: a
    # download (BINARIES present, `.runner` absent) that no enrollment
    # names as a slot of its family, with the repo its `_work` last
    # served. A further slot's dir mid-`register` — or kept for the next
    # `--slots N` — sits beside an enrolled slot of the same stem and is
    # not one; a dir with a `.runner` nothing reads is garbage, not a
    # download, and is not one either.
    #
    # @return [Array<OrphanedDir>]
    sig { returns(T::Array[OrphanedDir]) }
    def orphans
      enrolled = enrollments.map(&:dir)
      homes.flat_map do |home|
        runner_dirs(home).select { |dir| self.class.download?(dir) && enrolled.none? { |slot| RunnerSlots.sibling_dirs?(slot, dir) } }
          .map do |dir|
            OrphanedDir.new(dir: dir, display_dir: display_dir(dir), owner: self.class.owner(dir), checkout: RunnerWorkTree.checkout_of(dir))
          end
      end
    end

    # The enrollment in one dir the operator named (`--dir`, resolved by
    # the setup to the enrollment owner's home), whatever home it is
    # under; nil when the dir is not configured. Displayed relative to
    # this discovery's homes.
    #
    # @param dir [String] a runner install dir
    # @return [Enrollment, nil]
    sig { params(dir: String).returns(T.nilable(Enrollment)) }
    def at(dir)
      read(File.expand_path(dir))
    end

    # The dir as a human types it: `~/<rest>` under the operator's home,
    # `~<user>/<rest>` under another scanned user's, the dir itself
    # otherwise.
    #
    # @param dir [String] an absolute dir
    # @return [String]
    sig { params(dir: String).returns(String) }
    def display_dir(dir)
      under_home = self.class.relative_to(dir, @home)
      return "~/#{under_home}" if under_home

      @others.each do |user, home|
        under = self.class.relative_to(dir, home)
        return "~#{user}/#{under}" if under
      end
      dir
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

    # Every home scanned, the operator's first, each once (a job running
    # as the runner user is told its own home twice).
    #
    # @return [Array<String>]
    sig { returns(T::Array[String]) }
    def homes
      ([@home] + @others.values).uniq
    end

    # The runner install dirs under a home, sorted.
    #
    # @param home [String]
    # @return [Array<String>]
    sig { params(home: String).returns(T::Array[String]) }
    def runner_dirs(home)
      DIR_GLOBS.flat_map { |pattern| Dir.glob(File.join(home, pattern)) }.sort
    end

    # Parse a runner dir's .runner record. config.sh writes the file with
    # a UTF-8 BOM, so read with "bom|utf-8" or JSON.parse chokes on the
    # first byte. nil when absent or unreadable — an unconfigured dir —
    # and when the record names no registration id: config.sh always
    # writes one, so a record without it is not config.sh's.
    #
    # @param dir [String] a runner install dir
    # @return [Enrollment, nil]
    sig { params(dir: String).returns(T.nilable(Enrollment)) }
    def read(dir)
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
        display_dir: display_dir(dir),
        owner: self.class.owner(dir),
        pool: record["poolName"].to_s.empty? ? DEFAULT_POOL : record["poolName"].to_s,
      )
    rescue JSON::ParserError, Errno::ENOENT
      nil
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

      # The dir's owner by name; the uid when it has no passwd entry.
      #
      # @param dir [String]
      # @return [String]
      sig { params(dir: String).returns(String) }
      def owner(dir)
        uid = File.stat(dir).uid
        Etc.getpwuid(uid)&.name || uid.to_s
      end

      # The dir's path under a home; nil when it is not under it.
      #
      # @param dir [String]
      # @param home [String]
      # @return [String, nil]
      sig { params(dir: String, home: String).returns(T.nilable(String)) }
      def relative_to(dir, home)
        prefix = "#{home.chomp("/")}/"
        dir.start_with?(prefix) ? dir.delete_prefix(prefix) : nil
      end
    end
  end
end

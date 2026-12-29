# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/job_identity/darwin"
require "support/recorded_bootstrap_executor"
require "etc"
require "fileutils"
require "support/recording_ui"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::JobIdentity::DarwinTest < Minitest::Test
  # `colima list -j` answer for a running VM already at the agent's hint
  # (12 cpus / 24 GiB), so the provisioner has nothing to do.
  RUNNING_AGENT_VM_JSON = '{"name":"default","status":"Running","arch":"aarch64","cpus":12,' \
    '"memory":25769803776,"disk":107374182400,"runtime":"docker"}'

  # The sudoers drop-in a bootstrap over the same brew writes, so the
  # probe never drifts from the desire.
  SUDOERS_PROBE = ["sudo", "cat", "/etc/sudoers.d/ai-flow-agent"].freeze

  # The mac's owner lookup: the human installed brew, so the prefix — and
  # every other path a test makes — is theirs.
  HUMAN_OWNS_EVERYTHING = ->(_path) { "human" }

  # The scratch dir the `bootstrap` helper's default paths live under,
  # one per test: the dirs a test names itself are its own to remove.
  def setup
    super
    @scratch = Dir.mktmpdir("job-darwin-")
  end

  def teardown
    FileUtils.rm_rf(@scratch)
    super
  end

  # Filesystem-facing params always point at tmp paths: an already-provisioned
  # shared root (DDC dir included, stat'ing cooperative through the
  # executor) and no ~/.dev to migrate; and no deployment tap (the host's
  # Settings never decide a test), so identity-step tests stay focused.
  # Every path is the human's — the owner lookup never stats the host,
  # whose tmpdir is whoever runs the suite (on the box, a user named
  # ai-agent, which read as the agent owning the prefix). The Ui is a
  # recorder: pass one to read what the bootstrap said.
  def bootstrap(executor, **kwargs)
    defaults = {
      data_root: provisioned_root(executor), home_dev: File.join(@scratch, "absent-home-dev"),
      launch_agents_dir: Dir.mktmpdir("launch-agents-", @scratch), brew_executable: nil, owner_of: HUMAN_OWNS_EVERYTHING, tap: nil,
    }
    Dev::JobIdentity::Darwin.new(user: "ai-agent", runner_user: "human", executor: executor, ui: RecordingUi.new, **defaults.merge(kwargs))
  end

  # A shared root as a converged register left it: the DDC dir under it,
  # and its stat answering cooperative through the executor (made after
  # the executor, so the canned answer is added to it).
  def provisioned_root(executor)
    Dir.mktmpdir("data-root-", @scratch).tap do |root|
      FileUtils.mkdir_p(File.join(root, "ddc"))
      cooperative_root(root).each { |argv, answer| executor.answer_capture(argv, answer) }
    end
  end

  # The capture saying a shared root is cooperative: in the group, setgid.
  def cooperative_root(root)
    { ["stat", "-f", "%Sg %Sp", root] => "dev drwxrwsr-x\n" }
  end

  test "converge! is a no-op when the host is already converged" do
    Given "a host where every probe answers converged"
    executor = converged_identity_executor

    When "converging"
    bootstrap(executor).converge!

    Then "nothing was mutated"
    executor.runs.empty?
  end

  test "converge! creates the hidden non-admin user with its own home" do
    Given "a host missing only the agent user"
    executor = RecordedBootstrapExecutor.new(
      probe_results: {
        ["dseditgroup", "-o", "read", "dev"] => true,
        ["dseditgroup", "-o", "checkmember", "-m", "human", "dev"] => true,
        ["dseditgroup", "-o", "checkmember", "-m", "ai-agent", "dev"] => true,
      },
      capture_results: { SUDOERS_PROBE => sudoers_content },
    )

    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui).converge!

    Then "sysadminctl creates, dscl hides, createhomedir materializes — one step on the terminal"
    executor.runs == [
      ["sudo", "sysadminctl", "-addUser", "ai-agent", "-fullName", "AI Agent", "-shell", "/bin/zsh"],
      ["sudo", "dscl", ".", "create", "/Users/ai-agent", "IsHidden", "1"],
      ["sudo", "createhomedir", "-c", "-u", "ai-agent"],
    ]
    ui.rows == [[:step, "Creating the ai-agent user (non-admin)", 0]]
  end

  # plans#59: the group is the data root's (`dev`), the one name every
  # host uses — the Mac's `ai` is the legacy name, re-grouped below.
  test "converge! creates the dev group and enrolls both identities" do
    Given "a host missing the group"
    executor = RecordedBootstrapExecutor.new(
      probe_results: { ["id", "-u", "ai-agent"] => true },
      capture_results: { SUDOERS_PROBE => sudoers_content },
    )

    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui).converge!

    Then
    executor.runs == [
      ["sudo", "dseditgroup", "-o", "create", "dev"],
      ["sudo", "dseditgroup", "-o", "edit", "-a", "human", "-t", "user", "dev"],
      ["sudo", "dseditgroup", "-o", "edit", "-a", "ai-agent", "-t", "user", "dev"],
    ]
    ui.rows == [
      [:step, "Creating the dev group", 0],
      [:step, "Adding human to the dev group", 0],
      [:step, "Adding ai-agent to the dev group", 0],
    ]
  end

  test "converge! writes the sudoers drop-in only after visudo validates it" do
    Given "a host missing only the sudoers drop-in"
    executor = RecordedBootstrapExecutor.new(probe_results: identity_probes)

    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui).converge!

    Then "validate on a staging file, then install root-owned 0440, as one step"
    ui.rows == [[:step, "Installing the sudoers edge (/etc/sudoers.d/ai-flow-agent)", 0]]
    executor.runs.length == 2
    executor.runs.fetch(0).first(4) == ["sudo", "visudo", "-c", "-f"]
    executor.runs.fetch(1).first(6) == ["sudo", "install", "-m", "0440", "-o", "root"]
    executor.runs.fetch(1).last == "/etc/sudoers.d/ai-flow-agent"
  end

  # dev#569: the Mac's drop-in granted the agent brew as the operator — an
  # admin. The edge is retired on this platform too: a drop-in carrying
  # it is rewritten without it on the next register.
  test "converge! rewrites a drop-in still carrying the retired brew edge to the operator" do
    Given "a converged host whose drop-in grants the agent the operator's brew"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    stale = "#{sudoers_content(brew_executable: brew)}ai-agent ALL=(human) NOPASSWD:SETENV: #{brew}\n"
    executor = converged_identity_executor(brew_executable: brew, capture_results: { SUDOERS_PROBE => stale }.merge(cooperative_locks(brew)))
    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui, brew_executable: brew).converge!

    Then "re-staged, visudo-checked, re-installed — and nothing else ran"
    ui.rows == [[:step, "Installing the sudoers edge (/etc/sudoers.d/ai-flow-agent)", 0]]
    executor.runs.length == 2
    executor.runs.fetch(0).first(4) == ["sudo", "visudo", "-c", "-f"]
    executor.runs.fetch(1).last == "/etc/sudoers.d/ai-flow-agent"

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  test "converge! raises and never installs when visudo rejects the drop-in" do
    Given "visudo failing"
    executor = RecordedBootstrapExecutor.new(fail_matching: "visudo", probe_results: identity_probes)

    When "converging"
    bootstrap(executor).converge!

    Then "it raises and no install ran"
    raises Dev::JobIdentity::StepFailedError
  end

  test "converge! provisions a fresh shared root with cooperative modes" do
    Given "converged identities but no shared root"
    executor = converged_identity_executor
    parent = Dir.mktmpdir("shared-root-")
    shared_root = File.join(parent, "dev")

    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, data_root: shared_root, ui: ui).converge!

    Then "root and DDC dir exist, human-owned, group dev, setgid group-writable — and nothing is re-grouped"
    ui.rows == [
      [:step, "Provisioning the shared root at #{shared_root}", 0],
      [:step, "Provisioning the shared DDC at #{File.join(shared_root, "ddc")}", 0],
    ]
    File.directory?(shared_root)
    File.directory?(File.join(shared_root, "ddc"))
    executor.runs == [
      ["sudo", "chown", "human", shared_root],
      ["sudo", "chgrp", "dev", shared_root],
      ["sudo", "chmod", "2775", shared_root],
      ["sudo", "chown", "human", File.join(shared_root, "ddc")],
      ["sudo", "chgrp", "dev", File.join(shared_root, "ddc")],
      ["sudo", "chmod", "2775", File.join(shared_root, "ddc")],
    ]

    Cleanup
    FileUtils.rm_rf(parent)
  end

  test "converge! provisions the DDC dir under an existing shared root" do
    Given "a cooperative shared root provisioned before the DDC dir existed"
    shared_root = Dir.mktmpdir("shared-root-")
    executor = converged_identity_executor(capture_results: cooperative_root(shared_root))

    When "converging"
    bootstrap(executor, data_root: shared_root).converge!

    Then "only the DDC dir is provisioned (the root itself is left alone)"
    File.directory?(File.join(shared_root, "ddc"))
    executor.runs == [
      ["sudo", "chown", "human", File.join(shared_root, "ddc")],
      ["sudo", "chgrp", "dev", File.join(shared_root, "ddc")],
      ["sudo", "chmod", "2775", File.join(shared_root, "ddc")],
    ]

    Cleanup
    FileUtils.rm_rf(shared_root)
  end

  # dev#622: register converges what `dev runner status` inspects — the
  # group *and* the setgid bit, group-writable throughout, as the `_work`
  # grant does. The Mac's root sat in group `dev` without setgid (chgrp
  # alone had moved it off the legacy `ai` group), so register's ✓ steps
  # were followed by status's ✗. `-h` on the chgrp: symlinks are
  # re-grouped, never followed.
  test "converge! grants a shared root that is not the cooperative space status inspects — #{what}" do
    Given "a converged host whose shared root stats as #{stat.strip.inspect}"
    shared_root = Dir.mktmpdir("shared-root-")
    FileUtils.mkdir_p(File.join(shared_root, "ddc"))
    executor = converged_identity_executor(capture_results: { ["stat", "-f", "%Sg %Sp", shared_root] => stat })
    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, data_root: shared_root, ui: ui).converge!

    Then "the group, group-writable throughout, setgid on every dir — one step"
    executor.runs == [
      ["sudo", "chgrp", "-Rh", "dev", shared_root],
      ["sudo", "chmod", "-R", "g+rwX", shared_root],
      ["sudo", "find", shared_root, "-type", "d", "-exec", "chmod", "g+s", "{}", "+"],
    ]
    ui.rows == [[:step, "Granting the dev group cooperative access to #{shared_root}", 0]]

    Cleanup
    FileUtils.rm_rf(shared_root)

    Where
    what                                   | stat
    "in group dev without setgid"          | "dev drwxrwxr-x\n"
    "in the legacy ai group"               | "ai drwxrwsr-x\n"
    "in another group, not group-writable" | "staff drwxr-xr-x\n"
  end

  test "converge! runs no chmod on a shared root already 2775 in group dev" do
    Given "a converged host whose shared root stats cooperative"
    shared_root = Dir.mktmpdir("shared-root-")
    FileUtils.mkdir_p(File.join(shared_root, "ddc"))
    executor = converged_identity_executor(capture_results: cooperative_root(shared_root))

    When "converging"
    bootstrap(executor, data_root: shared_root).converge!

    Then
    executor.runs.empty?

    Cleanup
    FileUtils.rm_rf(shared_root)
  end

  test "converge! migrates ~/.dev artifacts into the shared root, leaving per-user state" do
    Given "a home data dir carrying artifacts and mutable state"
    executor = converged_identity_executor
    home_dev = Dir.mktmpdir("home-dev-")
    FileUtils.mkdir_p(File.join(home_dev, "engines", "ue5"))
    FileUtils.mkdir_p(File.join(home_dev, "cache"))
    FileUtils.mkdir_p(File.join(home_dev, "state"))
    parent = Dir.mktmpdir("shared-root-")
    shared_root = File.join(parent, "dev")

    When "converging"
    bootstrap(executor, data_root: shared_root, home_dev: home_dev).converge!

    Then "artifacts moved once; state stays per-user"
    File.directory?(File.join(shared_root, "engines", "ue5"))
    File.directory?(File.join(shared_root, "cache"))
    !File.exist?(File.join(home_dev, "engines"))
    File.directory?(File.join(home_dev, "state"))
    !File.exist?(File.join(shared_root, "state"))

    Cleanup
    FileUtils.rm_rf([home_dev, parent])
  end

  test "migration skips entries the shared root already holds" do
    Given "a cooperative shared root that already carries an engines tree"
    home_dev = Dir.mktmpdir("home-dev-")
    FileUtils.mkdir_p(File.join(home_dev, "engines", "stale"))
    shared_root = Dir.mktmpdir("shared-root-")
    FileUtils.mkdir_p(File.join(shared_root, "engines", "current"))
    executor = converged_identity_executor(capture_results: cooperative_root(shared_root))

    When "converging"
    bootstrap(executor, data_root: shared_root, home_dev: home_dev).converge!

    Then "the existing tree is untouched and the home copy stays put"
    File.directory?(File.join(shared_root, "engines", "current"))
    !File.exist?(File.join(shared_root, "engines", "stale"))
    File.directory?(File.join(home_dev, "engines", "stale"))

    Cleanup
    FileUtils.rm_rf([home_dev, shared_root])
  end

  test "an existing cooperative shared root is left alone (no mode churn)" do
    Given "an already-provisioned shared root carrying its DDC dir"
    executor = converged_identity_executor

    When "converging"
    bootstrap(executor).converge!

    Then
    executor.runs.empty?
  end

  # dev#374: the agent is a different brew user from the operator, and
  # Homebrew 7's tap trust is per user — without this step every tap
  # formula `dev deps` touched as the agent was refused, and a /build pass
  # ran `brew trust` itself to get on.
  test "converge! has the agent user trust the deployment's tap — as the agent, through sudo, the brew dev found" do
    Given "a converged host with brew (its lock dir cooperative) and the org tap"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    executor = converged_identity_executor(brew_executable: brew, capture_results: cooperative_locks(brew))
    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui, brew_executable: brew, tap: org_tap).converge!

    Then "the one step is brew trust as the agent, and it is the one thing said"
    executor.runs == [["sudo", "-H", "-u", "ai-agent", "--", "env", "HOMEBREW_NO_AUTO_UPDATE=1", brew, "trust", "--tap", "d3mlabs/d3mlabs"]]
    ui.rows == [[:step, "Trusting the tap d3mlabs/d3mlabs for ai-agent (brew loads nothing from a tap its user has not trusted)", 0]]

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  # dev#558: brew takes its locks in <prefix>/var/homebrew/locks (HOMEBREW_LOCKS,
  # not overridable), owned by the prefix owner — and every brew read by a
  # user with no API cache downloads the signed index under one. The agent's
  # first brew is the tap trust, so the lock dir is granted before it.
  test "converge! grants the group brew's lock dir — and the locks in it — before the agent's first brew, the tap trust" do
    Given "a converged host whose brew lock dir is the prefix owner's alone"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    executor = converged_identity_executor(brew_executable: brew)
    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui, brew_executable: brew, tap: org_tap).converge!

    Then "mkdir, regroup, group-writable throughout, setgid, the inheriting grant — then the trust; a step each"
    locks = File.join(prefix, "var", "homebrew", "locks")
    executor.runs == [
      ["sudo", "mkdir", "-p", locks],
      ["sudo", "chgrp", "-R", "dev", locks],
      ["sudo", "chmod", "-R", "g+rwX", locks],
      ["sudo", "chmod", "g+s", locks],
      ["sudo", "chmod", "+a", "group:dev allow read,write,append,file_inherit", locks],
      ["sudo", "-H", "-u", "ai-agent", "--", "env", "HOMEBREW_NO_AUTO_UPDATE=1", brew, "trust", "--tap", "d3mlabs/d3mlabs"],
    ]
    ui.rows.map { |row| row.first(2) } == [
      [:step, "Granting the dev group cooperative access to brew's lock dir #{locks} (locks inherit it)"],
      [:step, "Trusting the tap d3mlabs/d3mlabs for ai-agent (brew loads nothing from a tap its user has not trusted)"],
    ]

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  # dev#967: a lock is created with its creator's umask — the owner's
  # interactive brew left 0644 locks and the grant had to be repeated at
  # every register. The inheriting ACE makes every later lock the group's
  # at creation, so a cooperative dir without it is re-granted once.
  test "a cooperative lock dir whose locks do not inherit the grant is re-granted: the inheriting ACE lands" do
    Given "a converged host whose lock dir is in the group and setgid, carrying no inheriting entry"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    locks = File.join(prefix, "var", "homebrew", "locks")
    executor = converged_identity_executor(
      brew_executable: brew,
      capture_results: cooperative_locks(brew).merge(["ls", "-led", locks] => "drwxrwsr-x  2 human  dev  64 Dec 11 10:00 #{locks}\n"),
    )

    When "converging"
    bootstrap(executor, brew_executable: brew, tap: nil).converge!

    Then
    executor.runs.include?(["sudo", "chmod", "+a", "group:dev allow read,write,append,file_inherit", locks])

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  test "no lock dir step when the agent owns the prefix — it takes its own locks" do
    Given "a converged host whose brew prefix the agent owns"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    executor = converged_identity_executor(brew_executable: brew, owner_of: ->(_prefix) { "ai-agent" })

    When "converging"
    bootstrap(executor, brew_executable: brew, owner_of: ->(_prefix) { "ai-agent" }, tap: nil).converge!

    Then
    executor.runs.empty?
    bootstrap(executor, brew_executable: brew, owner_of: ->(_prefix) { "ai-agent" }).brew_locks_dir.nil?

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  test "brew_locks_cooperative? reads the dir's group and setgid and that locks inherit the group's write — #{what}" do
    Given
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    locks = File.join(prefix, "var", "homebrew", "locks")
    executor = RecordedBootstrapExecutor.new(capture_results: {
      ["stat", "-f", "%Sg %Sp", locks] => stat,
      ["ls", "-led", locks] => "drwxrwsr-x+ 2 human  dev  64 Dec 11 10:00 #{locks}\n#{ace}",
    })

    Expect
    bootstrap(executor, brew_executable: brew).brew_locks_cooperative? == cooperative

    Cleanup
    FileUtils.rm_rf(prefix)

    # dev#1090: macOS stores the granted `read,write,append` as the
    # directory's `list,add_file,add_subdirectory` and `ls -le` prints
    # those; the file dialect stays one row for an OS that echoes the
    # names back verbatim.
    Where
    what                                              | stat                 | ace                                                                   | cooperative
    "in the group, setgid, locks inherit"             | "dev drwxrwsr-x\n"   | " 0: group:dev allow list,add_file,add_subdirectory,file_inherit\n"   | true
    "the entry echoed in the file dialect"            | "dev drwxrwsr-x\n"   | " 0: group:dev allow read,write,append,file_inherit\n"                | true
    "an entry that does not inherit"                  | "dev drwxrwsr-x\n"   | " 0: group:dev allow list,add_file,add_subdirectory\n"                | false
    "an entry without the write (add_file)"           | "dev drwxrwsr-x\n"   | " 0: group:dev allow list,add_subdirectory,file_inherit\n"            | false
    "an entry for another group"                      | "dev drwxrwsr-x\n"   | " 0: group:staff allow list,add_file,add_subdirectory,file_inherit\n" | false
    "no entry"                                        | "dev drwxrwsr-x\n"   | ""                                                                    | false
    "not setgid"                                      | "dev drwxrwxr-x\n"   | " 0: group:dev allow list,add_file,add_subdirectory,file_inherit\n"   | false
    "the owner's group"                               | "admin drwxr-xr-x\n" | " 0: group:dev allow list,add_file,add_subdirectory,file_inherit\n"   | false
    "missing (stat says nothing)"                     | ""                   | ""                                                                    | false
  end

  # dev#1090: the reader matched the file-dialect names the grant wrote,
  # never what macOS prints for a directory, so a converged Mac read red
  # in every status and re-granted the lock dir on every register.
  test "a converged lock dir — its ACE printed in the directory dialect — gets no second grant: converge! runs no chmod" do
    Given "a converged host whose lock dir reads back as `ls -le` prints it on a Mac"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    executor = converged_identity_executor(brew_executable: brew, capture_results: cooperative_locks(brew))

    When "converging again"
    bootstrap(executor, brew_executable: brew, tap: nil).converge!

    Then
    executor.runs.empty?

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  test "converge! issues no trust step without brew on the host" do
    Given "a converged host without brew, and the org tap"
    executor = converged_identity_executor

    When "converging"
    bootstrap(executor, brew_executable: nil, tap: org_tap).converge!

    Then
    executor.runs.empty?
  end

  test "a brew without `trust` (nonzero exit) is a warning naming the by-hand command, not StepFailedError" do
    Given "a converged host whose brew predates `brew trust`"
    prefix = Dir.mktmpdir("brew-prefix-")
    brew = brew_in(prefix)
    executor = converged_identity_executor(fail_matching: "trust", brew_executable: brew)
    ui = RecordingUi.new

    When "converging"
    bootstrap(executor, ui: ui, brew_executable: brew, tap: org_tap).converge!

    Then "it ran, it was refused — the step failed, a note after it names the by-hand command — and register went on"
    executor.runs.count(&trusts) == 1
    ui.rows.fetch(-2) == [:step, "Trusting the tap d3mlabs/d3mlabs for ai-agent (brew loads nothing from a tap its user has not trusted)", 0]
    ui.rows.fetch(-1).fetch(0) == :note
    ui.rows.fetch(-1).fetch(1).start_with?("{{x}} could not trust the tap d3mlabs/d3mlabs for ai-agent")
    ui.rows.fetch(-1).fetch(1).include?("`sudo -iu ai-agent brew trust --tap d3mlabs/d3mlabs`")

    Cleanup
    FileUtils.rm_rf(prefix)
  end

  # A lambda, not a block: a one-parameter block is emitted as |argv,| by
  # the transform (rspockframework/ast-transform#21) and destructures an argv.
  def trusts
    ->(argv) { argv.include?("trust") }
  end

  def org_tap
    Dev::TapTrust::Tap.new(user: "d3mlabs", repo: "d3mlabs")
  end

  # The captures saying a brew's lock dir is already cooperative: in the
  # group, setgid, every lock open to the group — the ACE in the
  # directory dialect `ls -le` prints on a Mac (dev#1090).
  def cooperative_locks(brew)
    locks = File.join(File.dirname(File.dirname(brew)), "var", "homebrew", "locks")
    {
      ["stat", "-f", "%Sg %Sp", locks] => "dev drwxrwsr-x\n",
      ["ls", "-led", locks] => "drwxrwsr-x+ 2 human  dev  64 Dec 11 10:00 #{locks}\n 0: group:dev allow list,add_file,add_subdirectory,file_inherit\n",
    }
  end

  # A brew binary at <prefix>/bin/brew, as RunnerUser.brew_path finds one.
  def brew_in(prefix)
    File.join(prefix, "bin", "brew").tap do |brew|
      FileUtils.mkdir_p(File.dirname(brew))
      File.write(brew, "")
    end
  end

  # The identity probes (user, group, memberships) all answering converged.
  def identity_probes
    {
      ["id", "-u", "ai-agent"] => true,
      ["dseditgroup", "-o", "read", "dev"] => true,
      ["dseditgroup", "-o", "checkmember", "-m", "human", "dev"] => true,
      ["dseditgroup", "-o", "checkmember", "-m", "ai-agent", "dev"] => true,
    }
  end

  # The drop-in a bootstrap with the given brew writes.
  def sudoers_content(**bootstrap_kwargs)
    bootstrap(RecordedBootstrapExecutor.new, **bootstrap_kwargs).sudoers_content
  end

  # An executor whose identity probes (user, group, memberships, sudoers) all
  # answer converged, so shared-root and trust tests isolate their own step.
  # The sudoers drop-in on "disk" is the one a bootstrap with the same brew
  # would write, so the drop-in never drifts between probe and desire.
  #
  # @param fail_matching [String, nil] run() fails when the argv mentions this token
  # @param capture_results [Hash] further canned captures (a root's stat)
  # @param bootstrap_kwargs [Hash] what the bootstrap under test is built
  #   with that shapes the drop-in (`brew_executable:`)
  def converged_identity_executor(fail_matching: nil, capture_results: {}, **bootstrap_kwargs)
    RecordedBootstrapExecutor.new(
      fail_matching: fail_matching,
      probe_results: identity_probes,
      capture_results: { SUDOERS_PROBE => sudoers_content(**bootstrap_kwargs) }.merge(capture_results),
    )
  end

  test "ensure_engine! converges colima, the agent's engine record, and its VM" do
    Given "a host with none of the engine leg present"
    executor = RecordedBootstrapExecutor.new

    When "converging the engine"
    bootstrap(executor).ensure_engine!

    Then "sudo primed; colima installed; record written agent-owned; VM started at defaults"
    executor.runs.fetch(0) == ["sudo", "-v"]
    executor.runs.fetch(1) == ["brew", "install", "colima"]
    executor.runs.fetch(2) ==
      ["sudo", "-H", "-u", "ai-agent", "--", "mkdir", "-p", "/Users/ai-agent/.config/dev"]
    executor.runs.fetch(3).first(6) == ["sudo", "install", "-m", "0644", "-o", "ai-agent"]
    executor.runs.fetch(3).last == "/Users/ai-agent/.config/dev/config.yml"
    executor.runs.fetch(4) == [
      "sudo", "-H", "-u", "ai-agent", "--",
      "colima", "start",
      "--cpu", Dev::ColimaProvisioner::DEFAULT_CPUS.to_s,
      "--memory", Dev::ColimaProvisioner::DEFAULT_MEMORY_GIB.to_s,
      "--vm-type", "vz", "--vz-rosetta",
    ]
    executor.runs.length == 5
  end

  test "ensure_engine! sizes the VM from the repo's resources hint" do
    Given "a resources hint"
    executor = RecordedBootstrapExecutor.new

    When "converging the engine with sizing"
    bootstrap(executor).ensure_engine!(cpus: 12, memory_gib: 24, disk_gib: 250)

    Then
    executor.runs.last == [
      "sudo", "-H", "-u", "ai-agent", "--",
      "colima", "start", "--cpu", "12", "--memory", "24", "--disk", "250", "--vm-type", "vz", "--vz-rosetta",
    ]
  end

  test "ensure_engine! is a no-op (bar the sudo prime) when the leg is converged" do
    Given "colima installed, record written, VM running"
    executor = RecordedBootstrapExecutor.new(
      probe_results: { ["brew", "list", "--formula", "colima"] => true },
      capture_results: {
        ["sudo", "-n", "-H", "-u", "ai-agent", "--", "colima", "list", "-j"] => RUNNING_AGENT_VM_JSON,
        ["sudo", "cat", "/Users/ai-agent/.config/dev/config.yml"] => "container_engine: colima\n",
      },
    )

    When "converging the engine"
    bootstrap(executor).ensure_engine!

    Then
    executor.runs == [["sudo", "-v"]]
  end

  test "ensure_engine! merges the record into the identity's existing config" do
    Given "a config carrying another key"
    executor = RecordedBootstrapExecutor.new(
      probe_results: { ["brew", "list", "--formula", "colima"] => true },
      capture_results: {
        ["sudo", "-n", "-H", "-u", "ai-agent", "--", "colima", "list", "-j"] => RUNNING_AGENT_VM_JSON,
        ["sudo", "cat", "/Users/ai-agent/.config/dev/config.yml"] => "plans_repo: d3mlabs/plans\n",
      },
    )
    bs = bootstrap(executor)

    When "converging the engine"
    bs.ensure_engine!

    Then "the staged content keeps the existing key alongside the record"
    staged = bs.user_config_content("plans_repo: d3mlabs/plans\n")
    staged.include?("plans_repo: d3mlabs/plans")
    staged.include?("container_engine: colima")
  end

  test "the engine facts are colima's" do
    Given "a host with colima installed"
    executor = RecordedBootstrapExecutor.new(probe_results: { ["brew", "list", "--formula", "colima"] => true })

    Expect
    bootstrap(executor).engine_converged?
    bootstrap(executor).engine_fact == "colima installed (container engine)"
    !bootstrap(RecordedBootstrapExecutor.new).engine_converged?
  end

  test "group membership is dseditgroup's answer" do
    Given
    executor = RecordedBootstrapExecutor.new(probe_results: { ["dseditgroup", "-o", "checkmember", "-m", "human", "dev"] => true })

    Expect
    bootstrap(executor).group_member?("human")
    !bootstrap(executor).group_member?("ai-agent")
  end

  test "after_enroll! grants the _work tree cooperatively and wires the service" do
    Given "a freshly enrolled runner dir"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.d3mlabs-x.mac\n")
    agents_dir = Dir.mktmpdir("launch-agents-")
    plist = File.join(agents_dir, "actions.runner.d3mlabs-x.mac.plist")
    work = File.join(runner_dir, "_work")

    When "converging the post-enrollment steps"
    bootstrap(executor, launch_agents_dir: agents_dir).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then "the _work tree is made as the runner user's in group dev and gets the cooperative grant; the plist gets the service env; the service restarts"
    !File.directory?(work)
    executor.runs.include?(["sudo", "install", "-d", "-o", "human", "-g", "dev", "-m", "2775", work])
    executor.runs.include?(["sudo", "chgrp", "-R", "dev", work])
    executor.runs.include?(["sudo", "chmod", "-R", "g+rwX", work])
    executor.runs.include?(["sudo", "find", work, "-type", "d", "-exec", "chmod", "g+s", "{}", "+"])
    executor.runs.include?(["./svc.sh", "stop", { chdir: runner_dir }])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Set :Umask 2", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Set :EnvironmentVariables:AI_FLOW_AGENT_USER ai-agent", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Set :EnvironmentVariables:AI_FLOW_AGENT_GROUP dev", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Set :EnvironmentVariables:AI_FLOW_RUNNER_SLOT 1", plist])
    executor.runs.last == ["./svc.sh", "start", { chdir: runner_dir }]

    Cleanup
    FileUtils.rm_rf([runner_dir, agents_dir])
  end

  # ai-flow#116 / dev#485: ai-flow keys per-slot state (the agent's gem
  # home, a persistent workspace) by the slot number; only dev knows which
  # enrollment is which slot, so dev records it where it records the agent
  # user — this slot's service env.
  test "after_enroll! writes the slot number into that slot's service env" do
    Given "slot 3's freshly enrolled runner dir"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.d3mlabs-x.mac-3\n")
    agents_dir = Dir.mktmpdir("launch-agents-")
    plist = File.join(agents_dir, "actions.runner.d3mlabs-x.mac-3.plist")

    When "converging the post-enrollment steps for slot 3"
    bootstrap(executor, launch_agents_dir: agents_dir).after_enroll!(runner_dir: runner_dir, slot: 3)

    Then "the plist carries AI_FLOW_RUNNER_SLOT=3, between the service stop and start"
    stop = executor.runs.index(["./svc.sh", "stop", { chdir: runner_dir }])
    slot = executor.runs.index(["/usr/libexec/PlistBuddy", "-c", "Set :EnvironmentVariables:AI_FLOW_RUNNER_SLOT 3", plist])
    start = executor.runs.index(["./svc.sh", "start", { chdir: runner_dir }])
    !stop.nil? && !slot.nil? && !start.nil?
    stop < slot && slot < start

    Cleanup
    FileUtils.rm_rf([runner_dir, agents_dir])
  end

  test "after_enroll! uses the .service record verbatim when it is a plist path (macOS svc.sh shape)" do
    Given "a runner dir whose .service records the full plist path, as macOS svc.sh writes it"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    agents_dir = Dir.mktmpdir("launch-agents-")
    plist = File.join(agents_dir, "actions.runner.d3mlabs.mac.plist")
    File.write(File.join(runner_dir, ".service"), "#{plist}\n")

    When "converging the post-enrollment steps"
    bootstrap(executor, launch_agents_dir: agents_dir).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then "PlistBuddy targets the recorded path, not a re-joined one"
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Set :Umask 2", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Set :EnvironmentVariables:AI_FLOW_AGENT_USER ai-agent", plist])

    Cleanup
    FileUtils.rm_rf([runner_dir, agents_dir])
  end

  test "after_enroll! adds plist keys when Set finds none" do
    Given "PlistBuddy Set failing (fresh plist without the keys)"
    executor = RecordedBootstrapExecutor.new(fail_matching: "Set :")
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.d3mlabs-x.mac\n")
    agents_dir = Dir.mktmpdir("launch-agents-")
    plist = File.join(agents_dir, "actions.runner.d3mlabs-x.mac.plist")

    When "converging the post-enrollment steps"
    bootstrap(executor, launch_agents_dir: agents_dir).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then "Add fallbacks ran"
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Add :Umask integer 2", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Add :EnvironmentVariables:AI_FLOW_AGENT_USER string ai-agent", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Add :EnvironmentVariables:AI_FLOW_AGENT_GROUP string dev", plist])
    executor.runs.include?(["/usr/libexec/PlistBuddy", "-c", "Add :EnvironmentVariables:AI_FLOW_RUNNER_SLOT string 1", plist])

    Cleanup
    FileUtils.rm_rf([runner_dir, agents_dir])
  end

  test "after_enroll! raises when the runner dir carries no service record" do
    Given "a runner dir the ceremony never installed a service into"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")

    When "converging the post-enrollment steps"
    bootstrap(executor).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then
    raises Dev::JobIdentity::StepFailedError

    Cleanup
    FileUtils.rm_rf(runner_dir)
  end

  test "after_enroll! is the grant and the service, nothing about an agent CLI — what the identity needs beyond is the declaring project's" do
    Given "a brewless host"
    executor = RecordedBootstrapExecutor.new
    runner_dir = Dir.mktmpdir("runner-dir-")
    File.write(File.join(runner_dir, ".service"), "actions.runner.d3mlabs-x.mac\n")
    ui = RecordingUi.new

    When "converging the post-enrollment steps"
    bootstrap(executor, ui: ui).after_enroll!(runner_dir: runner_dir, slot: 1)

    Then "the grant and the service are steps; no note follows"
    ui.rows.fetch(0) == [:step, "Granting the dev group cooperative access to #{File.join(runner_dir, "_work")}", 0]
    ui.rows.fetch(1).fetch(0) == :step
    ui.rows.fetch(1).fetch(1).start_with?("Writing Umask 002 + AI_FLOW_AGENT_USER=ai-agent + AI_FLOW_AGENT_GROUP=dev + AI_FLOW_RUNNER_SLOT=1 into ")
    ui.rows.length == 2

    Cleanup
    FileUtils.rm_rf(runner_dir)
  end

  test "the user is the role's — whatever the declaration names" do
    Given "a role whose job identity is `ci`"
    executor = RecordedBootstrapExecutor.new

    When "converging"
    bootstrap(executor, user: "ci").converge!

    Then "every step targets the override"
    executor.runs.fetch(0) ==
      ["sudo", "sysadminctl", "-addUser", "ci", "-fullName", "AI Agent", "-shell", "/bin/zsh"]
    executor.probes.include?(["id", "-u", "ci"])
  end
end

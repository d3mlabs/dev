# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/runner_discovery"
require "dev/runner_teardown"
require "dev/runner_work_tree"
require "dev/slot_registration"
require "fileutils"
require "json"
require "stringio"
require "support/recording_ui"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::RunnerTeardownTest < Minitest::Test
  # Records every CLI invocation (system and capture alike, in order) and
  # answers captures from a responder, so a teardown runs end to end
  # against real tempdir runner dirs without svc.sh, config.sh or gh.
  class RecordingExecutor
    attr_reader :calls

    def initialize(&capture_responder)
      @capture_responder = capture_responder
      @calls = []
    end

    def capture(*argv, chdir: nil)
      @calls << { argv: argv, chdir: chdir }
      @capture_responder ? @capture_responder.call(argv) : ["", "", true]
    end

    def system(*argv, chdir: nil)
      @calls << { argv: argv, chdir: chdir }
      true
    end
  end

  # gh mints a remove token; du sizes a `_work` tree at 3 GiB; everything
  # else succeeds.
  def minting_responder
    lambda do |argv|
      next ["RMTOKEN\n", "", true] if argv.any? { |arg| arg.include?("remove-token") }
      next ["#{3 * 1024 * 1024}\t#{argv.last}\n", "", true] if argv.include?("du")

      ["", "", true]
    end
  end

  # --- resolution -------------------------------------------------------

  test "resolve by scope finds the one enrollment serving it" do
    Given "one enrollment per scope"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "JPSFF")

    When "resolving the scope"
    enrollment = build_teardown(home: home).resolve("JPDuchesne/snappy")

    Then
    enrollment.dir == dir
  end

  test "resolve by dir — #{form} — names the enrollment living there, scope-blind" do
    Given "two enrollments for one scope in two dirs"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    expected = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    reference = form == "absolute" ? expected : "~/actions-runner-snappy"

    When "resolving the dir"
    enrollment = build_teardown(home: home).resolve(reference)

    Then
    enrollment.dir == expected

    Where
    form         | _
    "absolute"   | nil
    "~-relative" | nil
  end

  test "resolve_all by scope names every slot this host has there, in slot order, whatever order discovery found them in (dev#470)" do
    Given "three slots of mac1 at the org and an unrelated repo enrollment"
    home = Dir.mktmpdir
    three = write_runner(home, "actions-runner-ai-ask-3", scope: "d3mlabs", name: "mac1-3")
    one = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1")
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    enrollments = build_teardown(home: home).resolve_all("d3mlabs")

    Then
    enrollments.map(&:dir) == [one, two, three]
  end

  test "resolve_all by dir is one slot; by a scope one enrollment serves, that one" do
    Given
    home = Dir.mktmpdir
    one = write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1")
    two = write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2")
    snappy = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    teardown = build_teardown(home: home)

    Expect
    teardown.resolve_all("~/actions-runner-ai-ask-2").map(&:dir) == [two]
    teardown.resolve_all(one).map(&:dir) == [one]
    teardown.resolve_all("JPDuchesne/snappy").map(&:dir) == [snappy]
  end

  test "resolve_all refuses a scope whose enrollments are not one set of slots: #{why}" do
    Given
    home = Dir.mktmpdir
    names.each_with_index { |name, i| write_runner(home, "actions-runner-#{i}", scope: "d3mlabs", name: name) }

    When
    build_teardown(home: home).resolve_all("d3mlabs")

    Then
    error = raises Dev::RunnerTeardown::AmbiguousEnrollmentError
    error.message.include?("~/actions-runner-0, ~/actions-runner-1")

    Where
    names                | why
    %w[mac1 mac1]        | "two dirs under one name (a --replace leftover)"
    %w[mac1 old-box]     | "two different bases"
    %w[mac1-2 other-2]   | "two slot-2s of different bases"
  end

  test "resolve by scope refuses several slots: it names one enrollment" do
    Given
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1")
    write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2")

    When
    build_teardown(home: home).resolve("d3mlabs")

    Then
    error = raises Dev::RunnerTeardown::AmbiguousEnrollmentError
    error.message.include?("2 slots on this host serve d3mlabs — name the dir instead: ~/actions-runner-ai-ask, ~/actions-runner-ai-ask-2")
  end

  test "resolve refuses an ambiguous scope, listing the dirs so the operator can name one" do
    Given "two enrollments for one scope"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When "resolving the scope"
    build_teardown(home: home).resolve("JPDuchesne/snappy")

    Then
    error = raises Dev::RunnerTeardown::AmbiguousEnrollmentError
    error.message.include?("~/actions-runner, ~/actions-runner-snappy")
  end

  test "resolve raises when nothing on this host matches #{reference.inspect}" do
    Given "one enrollment"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When "resolving something else"
    build_teardown(home: home).resolve(reference)

    Then
    error = raises Dev::RunnerTeardown::NoSuchEnrollmentError
    error.message.include?(reference)

    Where
    reference                | _
    "d3mlabs"                | nil
    "~/actions-runner-fresh" | nil
    "/opt/nope"              | nil
  end

  # --- teardown ---------------------------------------------------------

  test "teardown! stops + uninstalls the service, deregisters at the enrollment's own scope, clears the four files" do
    Given "an enrollment with an installed service"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    %w[.credentials .credentials_rsaparams].each { |f| File.write(File.join(dir, f), "secret") }
    File.write(File.join(dir, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF.service\n")
    File.write(File.join(dir, "config.sh"), "#!/bin/sh\n")
    exec = RecordingExecutor.new(&minting_responder)
    ui = RecordingUi.new
    teardown = build_teardown(home: home, executor: exec)

    When "tearing it down"
    teardown.teardown!(teardown.resolve("~/actions-runner"), ui: ui)

    Then "service first (sudo on Linux), then a remove-token at the repo scope, then config.sh remove — all in the dir; " \
         "the enrollment files are gone, the binaries are not; the Ui frames the enrollment, steps the service (a child), " \
         "spins the deregistration (captured) and notes exactly what happened"
    exec.calls == [
      { argv: ["sudo", "./svc.sh", "stop"], chdir: dir },
      { argv: ["sudo", "./svc.sh", "uninstall"], chdir: dir },
      { argv: ["gh", "api", "-X", "POST", "repos/JPDuchesne/snappy/actions/runners/remove-token", "--jq", ".token"],
        chdir: nil },
      { argv: ["./config.sh", "remove", "--token", "RMTOKEN"], chdir: dir },
    ]
    %w[.runner .credentials .credentials_rsaparams .service].none? { |f| File.exist?(File.join(dir, f)) }
    File.exist?(File.join(dir, "config.sh"))
    ui.rows == [
      [:frame, "Unregistering JPSFF from JPDuchesne/snappy (~/actions-runner)", 0],
      [:step, "Stopping + uninstalling the runner service", 1],
      [:spin, "Deregistering at JPDuchesne/snappy", 1],
      [:note, "{{v}} service stopped and uninstalled, registration removed, enrollment files cleared, no _work tree; binaries left in place", 1],
    ]
  end

  test "teardown! of another user's enrollment deregisters and clears the files as that user, through sudo (dev#310)" do
    Given "an enrollment whose dir belongs to the runner user — the teardown runs as the operator"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(dir, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF.service\n")
    exec = RecordingExecutor.new(&minting_responder)
    teardown = Dev::RunnerTeardown.new(discovery: Dev::RunnerDiscovery.new(home: home), executor: exec,
      host_platform: "linux-x64", home: home, current_user: "jpduchesne")
    enrollment = teardown.resolve("~/actions-runner-snappy")
    enrollment = Dev::RunnerDiscovery::Enrollment.new(dir: enrollment.dir, scope: enrollment.scope, name: enrollment.name,
      agent_id: enrollment.agent_id, service_installed: true, display_dir: enrollment.display_dir, owner: "runner", pool: enrollment.pool)

    When
    teardown.teardown!(enrollment, ui: quiet)

    Then "the unit is root's either way; config.sh and rm run as the owner; nothing is removed with the operator's hands"
    exec.calls == [
      { argv: ["sudo", "./svc.sh", "stop"], chdir: dir },
      { argv: ["sudo", "./svc.sh", "uninstall"], chdir: dir },
      { argv: ["gh", "api", "-X", "POST", "repos/JPDuchesne/snappy/actions/runners/remove-token", "--jq", ".token"],
        chdir: nil },
      { argv: ["sudo", "-u", "runner", "-H", "./config.sh", "remove", "--token", "RMTOKEN"], chdir: dir },
      { argv: ["sudo", "-u", "runner", "-H", "rm", "-f", ".runner", ".credentials", ".credentials_rsaparams", ".service"], chdir: dir },
      { argv: ["sudo", "-u", "runner", "-H", "rm", "-f", ".dev-registration"], chdir: dir },
    ]
    File.exist?(File.join(dir, ".runner"))
  end

  test "teardown! skips the service steps when no service is installed, and says so" do
    Given "an enrollment without a .service marker"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    exec = RecordingExecutor.new(&minting_responder)
    ui = RecordingUi.new
    teardown = build_teardown(home: home, executor: exec)

    When "tearing it down"
    teardown.teardown!(teardown.resolve("JPDuchesne/snappy"), ui: ui)

    Then "no svc.sh call; config.sh remove still runs"
    exec.calls.map { |c| c[:argv].first(2) } == [%w[gh api], ["./config.sh", "remove"]]
    ui.rows.none? { |kind, _text, _depth| kind == :step }
    ui.rows.include?([:note, "{{v}} no service installed, registration removed, enrollment files cleared, no _work tree; binaries left in place", 1])
    !File.exist?(File.join(dir, ".runner"))
  end

  test "teardown! mints the remove token at an org scope's orgs/ endpoint" do
    Given "an org enrollment"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-ai", scope: "d3mlabs", name: "mac-box")
    exec = RecordingExecutor.new(&minting_responder)
    teardown = build_teardown(home: home, executor: exec)

    When "tearing it down"
    teardown.teardown!(teardown.resolve("d3mlabs"), ui: quiet)

    Then
    exec.calls.fetch(0)[:argv].fetch(4) == "orgs/d3mlabs/actions/runners/remove-token"
  end

  test "teardown! on macOS drives svc.sh without sudo (a per-user LaunchAgent)" do
    Given "an enrollment with a service, on a Mac"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-ai", scope: "d3mlabs", name: "mac-box")
    File.write(File.join(dir, ".service"), "actions.runner.d3mlabs.mac-box.plist\n")
    exec = RecordingExecutor.new(&minting_responder)
    teardown = build_teardown(home: home, executor: exec, host_platform: "osx-arm64")

    When "tearing it down"
    teardown.teardown!(teardown.resolve("d3mlabs"), ui: quiet)

    Then
    exec.calls.first(2).map { |c| c[:argv] } == [["./svc.sh", "stop"], ["./svc.sh", "uninstall"]]
  end

  test "a registration the server no longer has counts as done: config.sh's 404 is reported, files still cleared" do
    Given "a config.sh remove that fails because the runner is gone server-side (superseded by --replace)"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(dir, ".credentials"), "secret")
    responder = lambda do |argv|
      next ["RMTOKEN\n", "", true] if argv.any? { |arg| arg.include?("remove-token") }
      next ["", "Failed: Removing runner from the server\nResponse status code does not indicate success: 404 (Not Found).", false] if argv.first == "./config.sh"

      ["", "", true]
    end
    ui = RecordingUi.new
    teardown = build_teardown(home: home, executor: RecordingExecutor.new(&responder))

    When "tearing it down"
    teardown.teardown!(teardown.resolve("~/actions-runner"), ui: ui)

    Then "no raise; the files are gone; the note says the registration was already gone"
    !File.exist?(File.join(dir, ".runner"))
    !File.exist?(File.join(dir, ".credentials"))
    ui.rows.last == [:note, "{{v}} no service installed, registration already gone from the server, enrollment files cleared, no _work tree; binaries left in place", 1]
  end

  test "any other config.sh remove failure is a TeardownFailedError carrying config.sh's output, files untouched" do
    Given "a config.sh remove that fails for a reason that is not a missing runner"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    responder = lambda do |argv|
      next ["RMTOKEN\n", "", true] if argv.any? { |arg| arg.include?("remove-token") }
      next ["", "Failed: Removing runner from the server\nconnect: network is unreachable", false] if argv.first == "./config.sh"

      ["", "", true]
    end
    teardown = build_teardown(home: home, executor: RecordingExecutor.new(&responder))

    When "tearing it down"
    teardown.teardown!(teardown.resolve("JPDuchesne/snappy"), ui: quiet)

    Then
    error = raises Dev::RunnerTeardown::TeardownFailedError
    error.message.include?("network is unreachable")
    File.exist?(File.join(dir, ".runner"))
  end

  test "a service that will not stop or uninstall is a TeardownFailedError before anything is deregistered" do
    Given "an svc.sh whose uninstall fails"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(dir, ".service"), "unit\n")
    exec = RecordingExecutor.new(&minting_responder)
    exec.define_singleton_method(:system) do |*argv, chdir: nil|
      @calls << { argv: argv, chdir: chdir }
      argv.last != "uninstall"
    end
    teardown = build_teardown(home: home, executor: exec)

    When "tearing it down"
    teardown.teardown!(teardown.resolve("~/actions-runner"), ui: quiet)

    Then "it stops at the service; config.sh remove never ran; the enrollment is intact"
    error = raises Dev::RunnerTeardown::TeardownFailedError
    error.message.include?("svc.sh uninstall")
    exec.calls.none? { |c| c[:argv].first == "./config.sh" }
    File.exist?(File.join(dir, ".service"))
  end

  test "a remove token that cannot be minted is a TeardownFailedError" do
    Given "a gh that cannot mint"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    responder = ->(_argv) { ["", "HTTP 404: Not Found (repo deleted)", false] }
    teardown = build_teardown(home: home, executor: RecordingExecutor.new(&responder))

    When "tearing it down"
    teardown.teardown!(teardown.resolve("JPDuchesne/snappy"), ui: quiet)

    Then
    error = raises Dev::RunnerTeardown::TeardownFailedError
    error.message.include?("remove-token")
  end

  # --- the _work tree (dev#1061) -----------------------------------------

  test "teardown! removes the slot's _work tree with the enrollment, saying what it drops and its size first — #{family}" do
    Given "an enrollment whose runner has run jobs (a _work tree), with its registration record"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-x", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(dir, "config.sh"), "#!/bin/sh\n")
    write_registration(dir, role: role) if role != :none
    work = write_work_tree(dir)
    exec = RecordingExecutor.new(&minting_responder)
    ui = RecordingUi.new
    teardown = build_teardown(home: home, executor: exec)

    When
    teardown.teardown!(teardown.resolve("~/actions-runner-x"), ui: ui)

    Then "du sized the tree before it went; the spin names what the family keeps there and the size; the tree and the record are gone, the binaries are not"
    exec.calls.include?({ argv: ["du", "-sk", work], chdir: nil })
    ui.rows.include?([:spin, "Removing ~/actions-runner-x/_work: #{holds} (3.0 GiB)", 1])
    ui.rows.last == [:note, "{{v}} no service installed, registration removed, enrollment files cleared, _work removed (3.0 GiB); binaries left in place", 1]
    !Dir.exist?(work)
    !File.exist?(File.join(dir, ".dev-registration"))
    File.exist?(File.join(dir, "config.sh"))

    Where
    family                                             | role                    | holds
    "a build host (no --role in its record)"           | nil                     | Dev::RunnerWorkTree::BUILD_CACHE
    "an agent slot (a declared role in its record)"    | "d3mlabs/ai-flow:agent" | Dev::RunnerWorkTree::SCRATCH
    "a lane at the repo (a role name in its record)"   | "agent"                 | Dev::RunnerWorkTree::SCRATCH
    "a slot from before the record, in no pool"        | :none                   | Dev::RunnerWorkTree::BUILD_CACHE
  end

  test "a slot from before the record in a runner group is another role's: its _work is scratch" do
    Given "a .runner naming a pool and no registration record"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_work_tree(dir)
    ui = RecordingUi.new
    teardown = build_teardown(home: home)

    When
    teardown.teardown!(teardown.resolve("d3mlabs"), ui: ui)

    Then
    ui.rows.include?([:spin, "Removing ~/actions-runner-agent/_work: #{Dev::RunnerWorkTree::SCRATCH} (3.0 GiB)", 1])
  end

  test "a _work tree du cannot size is still removed, its size told as unknown" do
    Given "a du that fails"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    work = write_work_tree(dir)
    responder = lambda do |argv|
      next ["RMTOKEN\n", "", true] if argv.any? { |arg| arg.include?("remove-token") }
      next ["", "du: cannot read directory", false] if argv.include?("du")

      ["", "", true]
    end
    ui = RecordingUi.new
    teardown = build_teardown(home: home, executor: RecordingExecutor.new(&responder))

    When
    teardown.teardown!(teardown.resolve("JPDuchesne/snappy"), ui: ui)

    Then
    ui.rows.include?([:spin, "Removing ~/actions-runner-snappy/_work: #{Dev::RunnerWorkTree::BUILD_CACHE} (size unknown)", 1])
    ui.rows.last == [:note, "{{v}} no service installed, registration removed, enrollment files cleared, _work removed (size unknown); binaries left in place", 1]
    !Dir.exist?(work)
  end

  test "another user's _work tree is sized and removed as that user, through sudo" do
    Given "an enrollment owned by the runner user, with a _work tree; the operator's sudo rm is what removes it"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    work = write_work_tree(dir)
    exec = RecordingExecutor.new(&minting_responder)
    exec.define_singleton_method(:system) do |*argv, chdir: nil|
      @calls << { argv: argv, chdir: chdir }
      FileUtils.rm_rf(argv.last) if argv.include?("rm") && argv.include?("-rf")
      true
    end
    teardown = Dev::RunnerTeardown.new(discovery: Dev::RunnerDiscovery.new(home: home), executor: exec,
      host_platform: "linux-x64", home: home, current_user: "jpduchesne")
    enrollment = owned_by("runner", teardown.resolve("~/actions-runner-snappy"))

    When
    teardown.teardown!(enrollment, ui: quiet)

    Then "du and rm run as the owner; nothing is removed with the operator's hands"
    exec.calls.include?({ argv: ["sudo", "-u", "runner", "-H", "du", "-sk", work], chdir: nil })
    exec.calls.include?({ argv: ["sudo", "-u", "runner", "-H", "rm", "-rf", work], chdir: nil })
    !Dir.exist?(work)
  end

  test "a _work tree that is still there after the removal is a TeardownFailedError naming it — the enrollment itself is gone" do
    Given "another user's enrollment whose sudo rm does nothing"
    home = Dir.mktmpdir
    dir = write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    work = write_work_tree(dir)
    teardown = Dev::RunnerTeardown.new(discovery: Dev::RunnerDiscovery.new(home: home), executor: RecordingExecutor.new(&minting_responder),
      host_platform: "linux-x64", home: home, current_user: "jpduchesne")
    enrollment = owned_by("runner", teardown.resolve("~/actions-runner-snappy"))

    When
    teardown.teardown!(enrollment, ui: quiet)

    Then
    error = raises Dev::RunnerTeardown::TeardownFailedError
    error.message.include?(work)
    Dir.exist?(work)
  end

  private

  # The enrollment as another user's: the dir's owner is who the teardown
  # acts as.
  def owned_by(owner, enrollment)
    Dev::RunnerDiscovery::Enrollment.new(dir: enrollment.dir, scope: enrollment.scope, name: enrollment.name,
      agent_id: enrollment.agent_id, service_installed: false, display_dir: enrollment.display_dir, owner: owner, pool: enrollment.pool)
  end

  # A `_work` tree the way the runner leaves one after a job: the job
  # checkout and its temp dir.
  def write_work_tree(dir)
    work = File.join(dir, "_work")
    FileUtils.mkdir_p(File.join(work, "snappy", "snappy", "Intermediate"))
    FileUtils.mkdir_p(File.join(work, "_temp"))
    File.write(File.join(work, "snappy", "snappy", "Intermediate", "state.bin"), "x" * 1024)
    work
  end

  # The registration record register writes beside `.runner`: `role` is
  # `--role` as typed, nil for a build host.
  def write_registration(dir, role:)
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "JPDuchesne/snappy", org: false, role: role, repo_given: false, confined_as: nil, dev_version: "0.9.45",
    )
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
  end

  def build_teardown(home:, executor: RecordingExecutor.new(&minting_responder), host_platform: "linux-x64")
    Dev::RunnerTeardown.new(
      discovery: Dev::RunnerDiscovery.new(home: home),
      executor: executor,
      host_platform: host_platform,
      home: home,
    )
  end

  # The Ui a teardown speaks through when the test is about what ran.
  def quiet
    Dev::NoUi.new(out: StringIO.new)
  end

  # A .runner record the way config.sh writes it (UTF-8 BOM + JSON).
  def write_runner(home, dir_name, scope:, name:, pool: nil)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => 1, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    dir
  end
end

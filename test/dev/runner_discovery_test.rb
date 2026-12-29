# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/slot_registration"
require "etc"
require "tmpdir"
require "fileutils"
require "json"

transform!(RSpock::AST::Transformation)
class Dev::RunnerDiscoveryTest < Minitest::Test
  test "enrollments reads every configured actions-runner dir under home" do
    Given "a home with two configured runner dirs and one unconfigured"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "JeanPhiippesMBP")
    write_runner(home, "actions-runner-ue-engine", scope: "d3mlabs/unreal-engine", name: "gaming-box")
    FileUtils.mkdir_p(File.join(home, "actions-runner-fresh")) # downloaded, never configured

    When "discovering"
    enrollments = Dev::RunnerDiscovery.new(home: home).enrollments

    Then "each .runner record surfaces as an enrollment, dir-ordered; the unconfigured dir is silent"
    enrollments.map { |e| [e.dir, e.scope, e.name] } == [
      [File.join(home, "actions-runner-cellbound3d"), "d3mlabs", "JeanPhiippesMBP"],
      [File.join(home, "actions-runner-ue-engine"), "d3mlabs/unreal-engine", "gaming-box"],
    ]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "enrollments sees the suffixless legacy dir too — a hand-made ~/actions-runner is an enrollment (#238)" do
    Given "a home with a suffixless runner dir beside a dev-made one, both configured for one scope"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runners-not-one", scope: "d3mlabs", name: "nope") # a sibling name, not a runner dir

    When "discovering"
    enrollments = Dev::RunnerDiscovery.new(home: home).enrollments

    Then "both enrollments surface, the legacy dir first; the look-alike dir does not"
    enrollments.map(&:dir) == [File.join(home, "actions-runner"), File.join(home, "actions-runner-snappy")]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an enrollment knows whether its service is installed (the .service marker svc.sh writes)" do
    Given "two enrollments, one with a .service marker"
    home = Dir.mktmpdir("operator-home-")
    with_service = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(with_service, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF.service\n")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When "discovering"
    installed = Dev::RunnerDiscovery.new(home: home).enrollments.map(&:service_installed)

    Then
    installed == [true, false]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a discovery that also looks under another user's home sees that user's enrollments, dir-ordered, displayed absolute (dev#310)" do
    Given "the operator's home and the runner user's, each with an enrollment"
    home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(runner_home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "JPSFF")

    When "discovering over both"
    enrollments = Dev::RunnerDiscovery.new(home: home).also_under(runner_home).enrollments

    Then "both, the runner user's by absolute dir; the original discovery is unchanged"
    enrollments.map { |e| [e.scope, e.display_dir] }.sort == [
      ["JPDuchesne/snappy", "~/actions-runner-snappy"],
      ["d3mlabs/cellbound-3d", File.join(runner_home, "actions-runner-cellbound-3d")],
    ].sort
    Dev::RunnerDiscovery.new(home: home).enrollments.map(&:scope) == ["JPDuchesne/snappy"]

    Cleanup
    FileUtils.rm_rf([home, runner_home])
  end

  test "an enrollment knows its owner — the user whose dir it is, which is the user its service runs as" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).owner == Etc.getpwuid(Process.uid).name

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an enrollment knows the runner group its registration joined (.runner poolName): the one fact that tells a lost enrollment's family, never its dir or name" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "JPSFF-ai-ask-2", pool: "ai-flow")

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).pool == "ai-flow"

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a record naming no pool is in GitHub's Default — every repo-scoped registration, and an org one placed nowhere" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", pool: nil)

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).pool == "Default"

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "an enrollment carries no label guessed from its dir name: the dir is a path, the record is the identity" do
    Expect
    !Dev::RunnerDiscovery::Enrollment.method_defined?(:dir_label)
  end

  test "an enrollment knows its registration's id (.runner agentId): what tells this host's own registration from a look-alike under the same name (dev#565)" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 74)

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).agent_id == 74

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a .runner record without an agentId is not an enrollment — config.sh always writes one, so a record without it is not config.sh's" do
    Given
    home = Dir.mktmpdir("operator-home-")
    dir = File.join(home, "actions-runner-snappy")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate({ "agentName" => "JPSFF", "gitHubUrl" => "https://github.com/JPDuchesne/snappy" })}")

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.empty?

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "display_dir is the dir relative to home with a ~, or absolute when outside home" do
    Given "an enrollment under home and one elsewhere"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    elsewhere = Dir.mktmpdir("elsewhere-")
    write_runner(elsewhere, "actions-runner-ue", scope: "d3mlabs/unreal-engine", name: "box")

    When "reading each"
    under_home = Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0)
    outside = Dev::RunnerDiscovery.read(File.join(elsewhere, "actions-runner-ue"), home: home)

    Then
    under_home.display_dir == "~/actions-runner-snappy"
    outside.display_dir == File.join(elsewhere, "actions-runner-ue")

    Cleanup
    FileUtils.rm_rf([home, elsewhere])
  end

  test "enrollments_for lists every local enrollment serving a scope, dir-ordered, and nothing else" do
    Given "two enrollments for one scope and one for another"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    discovery = Dev::RunnerDiscovery.new(home: home)

    Expect "the plural lookup is exact on the .runner scope"
    discovery.enrollments_for("JPDuchesne/snappy").map(&:dir) ==
      [File.join(home, "actions-runner"), File.join(home, "actions-runner-snappy")]
    discovery.enrollments_for("d3mlabs/cellbound-3d").map(&:dir) == [File.join(home, "actions-runner-cellbound3d")]
    discovery.enrollments_for("d3mlabs") == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "for_scope is the only enrollment serving a scope — nil when several do, so plurality never picks a winner" do
    Given "two enrollments for one scope"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    Expect
    Dev::RunnerDiscovery.new(home: home).for_scope("JPDuchesne/snappy").nil?

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "for_scope finds the enrollment serving a scope regardless of its dir name" do
    Given "an org enrollment living in a repo-named dir (its pre-org history)"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "JeanPhiippesMBP")

    When "looking up the org scope"
    enrollment = Dev::RunnerDiscovery.new(home: home).for_scope("d3mlabs")

    Then "the dir name does not matter — the .runner record does"
    enrollment.dir == File.join(home, "actions-runner-cellbound3d")
    enrollment.name == "JeanPhiippesMBP"

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "for_scope is nil when no enrollment serves the scope" do
    Given "a home with only a repo-scoped enrollment"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "box")

    Expect
    Dev::RunnerDiscovery.new(home: home).for_scope("d3mlabs").nil?

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "read parses the BOM config.sh writes and nils out garbage" do
    Given "a dir whose .runner is not JSON"
    home = Dir.mktmpdir("operator-home-")
    dir = File.join(home, "actions-runner-broken")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, ".runner"), "not json")

    Expect "garbage reads as unconfigured, never raises"
    Dev::RunnerDiscovery.read(dir).nil?
    Dev::RunnerDiscovery.new(home: home).enrollments == []

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- orphaned dirs (dev#1061) --------------------------------------------

  test "orphans are the downloads no enrolled family names: binaries, no .runner, no enrolled slot of the same stem" do
    Given "an agent family of two with slot 3 downloading (binaries, no .runner yet), a leftover dir of a retired naming, an empty dir and garbage"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent")
    write_runner(home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2")
    write_download(home, "actions-runner-agent-3")
    leftover = write_download(home, "actions-runner-JPSFF-ai-ask")
    FileUtils.mkdir_p(File.join(home, "actions-runner-empty"))
    garbage = File.join(home, "actions-runner-broken")
    FileUtils.mkdir_p(garbage)
    File.write(File.join(garbage, "config.sh"), "#!/bin/sh\n")
    File.chmod(0o755, File.join(garbage, "config.sh"))
    File.write(File.join(garbage, ".runner"), "not json")

    When
    orphans = Dev::RunnerDiscovery.new(home: home).orphans

    Then "the leftover alone: slot 3 is the family's, the empty dir is no download, the garbage has a record nothing reads"
    orphans.map(&:dir) == [leftover]
    orphans.first.display_dir == "~/actions-runner-JPSFF-ai-ask"
    orphans.first.owner == Etc.getpwuid(Process.uid).name

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "a download beside no enrollment at all is an orphan — the first slot's dir mid-register is one for the seconds config.sh takes" do
    Given
    home = Dir.mktmpdir("operator-home-")
    download = write_download(home, "actions-runner-snappy")

    Expect
    Dev::RunnerDiscovery.new(home: home).orphans.map(&:dir) == [download]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "orphans under another user's home are found too, displayed absolute, owned by whoever owns the dir" do
    Given "an operator home with nothing, a runner home with a leftover"
    home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    leftover = write_download(runner_home, "actions-runner-old")

    When
    orphans = Dev::RunnerDiscovery.new(home: home).also_under(runner_home).orphans

    Then
    orphans.map(&:dir) == [leftover]
    orphans.first.display_dir == leftover

    Cleanup
    FileUtils.rm_rf([home, runner_home])
  end

  test "an unregistered slot's dir is an orphan once its family is gone, and not while a sibling slot is enrolled" do
    Given "slot 1 unregistered (binaries left), slot 2 still enrolled"
    home = Dir.mktmpdir("operator-home-")
    unregistered = write_download(home, "actions-runner-agent")
    write_runner(home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2")
    discovery = Dev::RunnerDiscovery.new(home: home)

    When "read while slot 2 is enrolled, then after slot 2 goes too"
    while_enrolled = discovery.orphans
    FileUtils.rm_f(File.join(home, "actions-runner-agent-2", ".runner"))
    File.write(File.join(home, "actions-runner-agent-2", "config.sh"), "#!/bin/sh\n")
    File.chmod(0o755, File.join(home, "actions-runner-agent-2", "config.sh"))
    after = discovery.orphans

    Then "named by the family while slot 2 is enrolled; both orphans after"
    while_enrolled == []
    after.map(&:dir) == [unregistered, File.join(home, "actions-runner-agent-2")]

    Cleanup
    FileUtils.rm_rf(home)
  end

  # --- slot ids (dev#1068) ------------------------------------------------

  test "id_of reads a slot id offline — #{why}" do
    Given "a .runner record and, when the slot keeps one, its registration record"
    home = Dir.mktmpdir("operator-home-")
    dir = write_runner(home, "actions-runner-x", scope: scope, name: name, pool: pool)
    write_registration(dir, role: role, org: !scope.include?("/")) unless role == :none

    When
    discovery = Dev::RunnerDiscovery.new(home: home)
    id = discovery.id_of(discovery.enrollments.fetch(0))

    Then
    id.to_s == expected

    Cleanup
    FileUtils.rm_rf(home)

    Where
    scope               | pool      | name           | role                    | expected                                 | why
    "d3mlabs"           | "ai-flow" | "box-agent"    | "d3mlabs/ai-flow:agent" | "d3mlabs:ai-flow:agent:1"                | "an org slot: scope, the record's pool, the role the address names, ordinal 1 unsuffixed"
    "d3mlabs"           | "ai-flow" | "box-agent-3"  | "d3mlabs/ai-flow:agent" | "d3mlabs:ai-flow:agent:3"                | "the ordinal is the name's suffix"
    "d3mlabs"           | "Default" | "box"          | nil                     | "d3mlabs:Default:build-host:1"           | "an org build host (no --role) sits in Default, which the id spells"
    "d3mlabs"           | "ue-farm" | "box"          | nil                     | "d3mlabs:ue-farm:build-host:1"           | "a human pool: the build host in its group"
    "d3mlabs"           | "ai-flow" | "box-agent"    | :none                   | "d3mlabs:ai-flow:ai-flow:1"              | "no record in a group: the pool's name stands for the role"
    "d3mlabs"           | "Default" | "box"          | :none                   | "d3mlabs:Default:build-host:1"           | "no record in no group: a build host"
    "JPDuchesne/snappy" | "Default" | "JPSFF"        | nil                     | "JPDuchesne/snappy:build-host:1"         | "a repo build host: no group segment"
    "JPDuchesne/snappy" | "Default" | "JPSFF-agent"  | "d3mlabs/ai-flow:agent" | "JPDuchesne/snappy:agent:1"              | "a lane at a repo: the role, no group"
    "JPDuchesne/snappy" | "Default" | "JPSFF-agent"  | "agent"                 | "JPDuchesne/snappy:agent:1"              | "a role by the name the checkout declared"
  end

  test "ids maps every enrollment to its slot id, in discovery order" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-a", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-b", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    ids = Dev::RunnerDiscovery.new(home: home).ids

    Then
    ids.keys.map(&:name) == %w[box-agent JPSFF]
    ids.values.map(&:to_s) == ["d3mlabs:ai-flow:ai-flow:1", "JPDuchesne/snappy:build-host:1"]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "matching selects every slot the id covers — #{selector} → #{expected.inspect}" do
    Given "three agent slots and an orchestrator at d3mlabs, a slot in a human pool there (no record: the pool names its role), and a repo build host"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-agent-3", scope: "d3mlabs", name: "box-agent-3", pool: "ai-flow")
    write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    write_runner(home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2", pool: "ai-flow")
    write_runner(home, "actions-runner-orch", scope: "d3mlabs", name: "box-orchestrator", pool: "ai-orchestrator")
    write_runner(home, "actions-runner-farm", scope: "d3mlabs", name: "box", pool: "ue-farm")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    matches = Dev::RunnerDiscovery.new(home: home).matching(Dev::RunnerFamily::Id.parse(selector))

    Then "family by family, slot order within — whatever order discovery found them in"
    matches.map(&:name) == expected

    Cleanup
    FileUtils.rm_rf(home)

    Where
    selector                          | expected
    "d3mlabs:ai-flow:ai-flow"         | %w[box-agent box-agent-2 box-agent-3]
    "d3mlabs:ai-flow:ai-flow:2"       | %w[box-agent-2]
    "d3mlabs:ai-flow"                 | %w[box-agent box-agent-2 box-agent-3]
    "d3mlabs:ue-farm:ue-farm"         | %w[box]
    "d3mlabs"                         | %w[box-agent box-agent-2 box-agent-3 box-orchestrator box]
    "D3MLABS"                         | %w[box-agent box-agent-2 box-agent-3 box-orchestrator box]
    "JPDuchesne/snappy"               | %w[JPSFF]
    "JPDuchesne/snappy:build-host:1"  | %w[JPSFF]
    "d3mlabs:Default"                 | []
    "d3mlabs:ai-flow:agent"           | []
  end

  test "matching sorts families by id, so d3mlabs lists ai-flow's slots before ai-orchestrator's and ue-farm's" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-z", scope: "d3mlabs", name: "box", pool: "ue-farm")
    write_runner(home, "actions-runner-y", scope: "d3mlabs", name: "box-orchestrator", pool: "ai-orchestrator")
    write_runner(home, "actions-runner-x", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")

    When
    matches = Dev::RunnerDiscovery.new(home: home).matching(Dev::RunnerFamily::Id.parse("d3mlabs"))

    Then
    matches.map(&:name) == %w[box-agent box-orchestrator box]

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "resolve names enrollments by id, by prefix, or by dir — #{reference}" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-ai-ask-3", scope: "d3mlabs", name: "mac1-3", pool: "ai-flow")
    write_runner(home, "actions-runner-ai-ask", scope: "d3mlabs", name: "mac1", pool: "ai-flow")
    write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "mac1-2", pool: "ai-flow")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    %w[actions-runner-ai-ask actions-runner-ai-ask-2 actions-runner-ai-ask-3].each do |dir|
      write_registration(File.join(home, dir), role: "d3mlabs/ai-flow:agent", org: true)
    end

    When
    resolved = Dev::RunnerDiscovery.new(home: home).resolve(reference.sub("HOME", home))

    Then
    resolved.map(&:name) == expected

    Cleanup
    FileUtils.rm_rf(home)

    Where
    reference                          | expected
    "d3mlabs:ai-flow:agent"            | %w[mac1 mac1-2 mac1-3]
    "d3mlabs:ai-flow:agent:2"          | %w[mac1-2]
    "d3mlabs:ai-flow"                  | %w[mac1 mac1-2 mac1-3]
    "d3mlabs"                          | %w[mac1 mac1-2 mac1-3]
    "JPDuchesne/snappy"                | %w[JPSFF]
    "JPDuchesne/snappy:build-host"     | %w[JPSFF]
    "~/actions-runner-ai-ask-2"        | %w[mac1-2]
    "HOME/actions-runner-ai-ask-2"     | %w[mac1-2]
  end

  test "resolve refuses a slot id two dirs answer to (a --replace leftover), naming the dirs that do" do
    Given "two dirs enrolled under one name"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    Dev::RunnerDiscovery.new(home: home).resolve("JPDuchesne/snappy:build-host:1")

    Then
    error = raises Dev::RunnerDiscovery::AmbiguousEnrollmentError
    error.message.include?("2 dirs on this host hold slot JPDuchesne/snappy:build-host:1 — name the dir instead: ~/actions-runner, ~/actions-runner-snappy")

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "the family id two such dirs share names them both — the family goes whole" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    Expect
    Dev::RunnerDiscovery.new(home: home).resolve("JPDuchesne/snappy:build-host").length == 2

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "resolve raises when nothing on this host matches #{reference.inspect}, naming what the host has" do
    Given "one enrollment"
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    Dev::RunnerDiscovery.new(home: home).resolve(reference)

    Then
    error = raises Dev::RunnerDiscovery::NoSuchEnrollmentError
    error.message.include?(reference)
    error.message.include?(has)

    Cleanup
    FileUtils.rm_rf(home)

    Where
    reference                        | has
    "d3mlabs"                        | "this host has JPDuchesne/snappy:build-host"
    "JPDuchesne/snappy:agent"        | "this host has JPDuchesne/snappy:build-host"
    "JPDuchesne/snappy:build-host:2" | "this host has JPDuchesne/snappy:build-host"
    "~/actions-runner-fresh"         | "no enrollment lives in"
    "/opt/nope"                      | "no enrollment lives in"
  end

  test "resolve refuses a reference that is neither a dir nor an id" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    Dev::RunnerDiscovery.new(home: home).resolve("d3mlabs:ai-flow:agent:two")

    Then
    raises Dev::RunnerFamily::Id::MalformedIdError

    Cleanup
    FileUtils.rm_rf(home)
  end

  test "ids and resolve span the runner user's home too: a host whose slots all live there is not empty (dev#1068)" do
    Given "an enrollment under the runner user's home alone"
    operator_home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    write_runner(runner_home, "actions-runner-ai-ask", scope: "d3mlabs", name: "JPSFF-ai-ask", pool: "ai-flow")
    write_registration(File.join(runner_home, "actions-runner-ai-ask"), role: "d3mlabs/ai-flow:agent", org: true)

    When
    narrow = Dev::RunnerDiscovery.new(home: operator_home)
    wide = narrow.also_under(runner_home)

    Then
    narrow.ids.empty?
    wide.ids.values.map(&:to_s) == ["d3mlabs:ai-flow:agent:1"]
    wide.resolve("d3mlabs:ai-flow:agent").map(&:dir) == [File.join(runner_home, "actions-runner-ai-ask")]
    wide.resolve(File.join(runner_home, "actions-runner-ai-ask")).map(&:name) == ["JPSFF-ai-ask"]

    Cleanup
    FileUtils.rm_rf([operator_home, runner_home])
  end

  private

  # The registration record register writes beside `.runner`: `role` is
  # `--role` as typed, nil for a build host.
  def write_registration(dir, role:, org:)
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "JPDuchesne/snappy", org: org, role: role, repo_given: false, confined_as: nil, dev_version: "0.9.45",
    )
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
  end

  # A runner download the way `register` leaves one before config.sh, or
  # `unregister` after: the executable entry script, no `.runner`.
  def write_download(home, dir_name)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "config.sh"), "#!/bin/sh\n")
    File.chmod(0o755, File.join(dir, "config.sh"))
    dir
  end

  # A .runner record the way config.sh writes it: UTF-8 BOM + JSON with
  # agentId/agentName/poolName/gitHubUrl (scope "owner" or "owner/repo").
  def write_runner(home, dir_name, scope:, name:, agent_id: 1, pool: "Default")
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => agent_id, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}", "workFolder" => "_work" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.pretty_generate(record)}")
    dir
  end
end

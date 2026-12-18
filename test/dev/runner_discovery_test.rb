# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/runner_discovery"
require "etc"
require "tmpdir"
require "fileutils"
require "json"

transform!(RSpock::AST::Transformation)
class Dev::RunnerDiscoveryTest < Minitest::Test
  test "enrollments reads every configured actions-runner dir under home" do
    Given "a home with two configured runner dirs and one unconfigured"
    home = Dir.mktmpdir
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
  end

  test "enrollments sees the suffixless legacy dir too — a hand-made ~/actions-runner is an enrollment (#238)" do
    Given "a home with a suffixless runner dir beside a dev-made one, both configured for one scope"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runners-not-one", scope: "d3mlabs", name: "nope") # a sibling name, not a runner dir

    When "discovering"
    enrollments = Dev::RunnerDiscovery.new(home: home).enrollments

    Then "both enrollments surface, the legacy dir first; the look-alike dir does not"
    enrollments.map(&:dir) == [File.join(home, "actions-runner"), File.join(home, "actions-runner-snappy")]
  end

  test "an enrollment knows whether its service is installed (the .service marker svc.sh writes)" do
    Given "two enrollments, one with a .service marker"
    home = Dir.mktmpdir
    with_service = write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    File.write(File.join(with_service, ".service"), "actions.runner.JPDuchesne-snappy.JPSFF.service\n")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When "discovering"
    installed = Dev::RunnerDiscovery.new(home: home).enrollments.map(&:service_installed)

    Then
    installed == [true, false]
  end

  test "a discovery that also looks under another user's home sees that user's enrollments, dir-ordered, displayed `~<user>`-relative (dev#310, dev#1065)" do
    Given "the operator's home and the runner user's, each with an enrollment"
    home = Dir.mktmpdir
    runner_home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(runner_home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "JPSFF")

    When "discovering over both"
    enrollments = Dev::RunnerDiscovery.new(home: home).also_under(runner_home, user: "runner").enrollments

    Then "both, the runner user's under its `~runner`, so the home says whose enrollment it is; the original discovery is unchanged"
    enrollments.map { |e| [e.scope, e.display_dir] }.sort == [
      ["JPDuchesne/snappy", "~/actions-runner-snappy"],
      ["d3mlabs/cellbound-3d", "~runner/actions-runner-cellbound-3d"],
    ].sort
    Dev::RunnerDiscovery.new(home: home).enrollments.map(&:scope) == ["JPDuchesne/snappy"]
  end

  test "a job running as the runner user is told its own home twice and scans it once, `~`-relative: the operator's home wins the display" do
    Given
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    When
    enrollments = Dev::RunnerDiscovery.new(home: home).also_under(home, user: "runner").enrollments

    Then
    enrollments.map(&:display_dir) == ["~/actions-runner-snappy"]
  end

  test "an enrollment knows its owner — the user whose dir it is, which is the user its service runs as" do
    Given
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).owner == Etc.getpwuid(Process.uid).name
  end

  test "an enrollment knows the runner group its registration joined (.runner poolName): the one fact that tells a lost enrollment's family, never its dir or name" do
    Given
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-ai-ask-2", scope: "d3mlabs", name: "JPSFF-ai-ask-2", pool: "ai-flow")

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).pool == "ai-flow"
  end

  test "a record naming no pool is in GitHub's Default — every repo-scoped registration, and an org one placed nowhere" do
    Given
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", pool: nil)

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).pool == "Default"
  end

  test "an enrollment carries no label guessed from its dir name: the dir is a path, the record is the identity" do
    Expect
    !Dev::RunnerDiscovery::Enrollment.method_defined?(:dir_label)
  end

  test "an enrollment knows its registration's id (.runner agentId): what tells this host's own registration from a look-alike under the same name (dev#565)" do
    Given
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF", agent_id: 74)

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.fetch(0).agent_id == 74
  end

  test "a .runner record without an agentId is not an enrollment — config.sh always writes one, so a record without it is not config.sh's" do
    Given
    home = Dir.mktmpdir
    dir = File.join(home, "actions-runner-snappy")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate({ "agentName" => "JPSFF", "gitHubUrl" => "https://github.com/JPDuchesne/snappy" })}")

    Expect
    Dev::RunnerDiscovery.new(home: home).enrollments.empty?
  end

  test "display_dir is the dir relative to home with a ~, `~<user>`-relative under another scanned user's home, or absolute when under neither" do
    Given "an enrollment under home, one under the runner user's home, one elsewhere"
    home = Dir.mktmpdir
    runner_home = Dir.mktmpdir
    elsewhere = Dir.mktmpdir
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(runner_home, "actions-runner-agent", scope: "d3mlabs", name: "JPSFF-agent")
    write_runner(elsewhere, "actions-runner-ue", scope: "d3mlabs/unreal-engine", name: "box")
    discovery = Dev::RunnerDiscovery.new(home: home).also_under(runner_home, user: "runner")

    When "reading each"
    under_home = discovery.at(File.join(home, "actions-runner-snappy"))
    under_runner = discovery.at(File.join(runner_home, "actions-runner-agent"))
    outside = discovery.at(File.join(elsewhere, "actions-runner-ue"))

    Then
    under_home.display_dir == "~/actions-runner-snappy"
    under_runner.display_dir == "~runner/actions-runner-agent"
    outside.display_dir == File.join(elsewhere, "actions-runner-ue")
  end

  test "enrollments_for lists every local enrollment serving a scope, dir-ordered, and nothing else" do
    Given "two enrollments for one scope and one for another"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    discovery = Dev::RunnerDiscovery.new(home: home)

    Expect "the plural lookup is exact on the .runner scope"
    discovery.enrollments_for("JPDuchesne/snappy").map(&:dir) ==
      [File.join(home, "actions-runner"), File.join(home, "actions-runner-snappy")]
    discovery.enrollments_for("d3mlabs/cellbound-3d").map(&:dir) == [File.join(home, "actions-runner-cellbound3d")]
    discovery.enrollments_for("d3mlabs") == []
  end

  test "for_scope is the only enrollment serving a scope — nil when several do, so plurality never picks a winner" do
    Given "two enrollments for one scope"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner", scope: "JPDuchesne/snappy", name: "JPSFF")
    write_runner(home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")

    Expect
    Dev::RunnerDiscovery.new(home: home).for_scope("JPDuchesne/snappy").nil?
  end

  test "for_scope finds the enrollment serving a scope regardless of its dir name" do
    Given "an org enrollment living in a repo-named dir (its pre-org history)"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs", name: "JeanPhiippesMBP")

    When "looking up the org scope"
    enrollment = Dev::RunnerDiscovery.new(home: home).for_scope("d3mlabs")

    Then "the dir name does not matter — the .runner record does"
    enrollment.dir == File.join(home, "actions-runner-cellbound3d")
    enrollment.name == "JeanPhiippesMBP"
  end

  test "for_scope is nil when no enrollment serves the scope" do
    Given "a home with only a repo-scoped enrollment"
    home = Dir.mktmpdir
    write_runner(home, "actions-runner-cellbound3d", scope: "d3mlabs/cellbound-3d", name: "box")

    Expect
    Dev::RunnerDiscovery.new(home: home).for_scope("d3mlabs").nil?
  end

  test "read parses the BOM config.sh writes and nils out garbage" do
    Given "a dir whose .runner is not JSON"
    home = Dir.mktmpdir
    dir = File.join(home, "actions-runner-broken")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, ".runner"), "not json")

    Expect "garbage reads as unconfigured, never raises"
    Dev::RunnerDiscovery.new(home: home).at(dir).nil?
    Dev::RunnerDiscovery.new(home: home).enrollments == []
  end

  # --- orphaned dirs (dev#1061) --------------------------------------------

  test "orphans are the downloads no enrolled family names: binaries, no .runner, no enrolled slot of the same stem" do
    Given "an agent family of two with slot 3 downloading (binaries, no .runner yet), a leftover dir of a retired naming, an empty dir and garbage"
    home = Dir.mktmpdir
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
  end

  test "a download beside no enrollment at all is an orphan — the first slot's dir mid-register is one for the seconds config.sh takes" do
    Given
    home = Dir.mktmpdir
    download = write_download(home, "actions-runner-snappy")

    Expect
    Dev::RunnerDiscovery.new(home: home).orphans.map(&:dir) == [download]
  end

  test "orphans under another user's home are found too, displayed under its `~<user>`, owned by whoever owns the dir" do
    Given "an operator home with nothing, a runner home with a leftover"
    home = Dir.mktmpdir
    runner_home = Dir.mktmpdir
    leftover = write_download(runner_home, "actions-runner-old")

    When
    orphans = Dev::RunnerDiscovery.new(home: home).also_under(runner_home, user: "runner").orphans

    Then
    orphans.map(&:dir) == [leftover]
    orphans.first.display_dir == "~runner/actions-runner-old"
  end

  test "an orphan names the repo its _work last served, read from the tree (dev#1065) — #{what}" do
    Given
    home = Dir.mktmpdir
    leftover = write_download(home, "actions-runner-old")
    tracked.each_with_index do |repo, i|
      tracking = File.join(leftover, "_work", "_PipelineMapping", repo, "PipelineFolder.json")
      FileUtils.mkdir_p(File.dirname(tracking))
      File.write(tracking, "{}")
      # The runner rewrites the tracking file on each job: the newest is the repo last served.
      File.utime(Time.now, Time.now - 1000 + i, tracking)
    end
    if checked_out
      config = File.join(leftover, "_work", checked_out.split("/").fetch(1), checked_out.split("/").fetch(1), ".git", "config")
      FileUtils.mkdir_p(File.dirname(config))
      File.write(config, "[core]\n\trepositoryformatversion = 0\n[remote \"origin\"]\n\turl = #{remote % checked_out}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n")
    end

    Expect
    [Dev::RunnerDiscovery.new(home: home).orphans.fetch(0).checkout] == [checkout]

    Where
    what                                              | tracked                                 | checked_out         | remote                          | checkout
    "no _work at all"                                 | []                                      | nil                 | ""                              | nil
    "one repo tracked"                                | ["JPDuchesne/snappy"]                   | nil                 | ""                              | "JPDuchesne/snappy"
    "two tracked: the one last served"                | ["d3mlabs/plans", "d3mlabs/dev"]        | nil                 | ""                              | "d3mlabs/dev"
    "the tracking wins over the checkout"             | ["JPDuchesne/snappy"]                   | "d3mlabs/dev"       | "https://github.com/%s"         | "JPDuchesne/snappy"
    "nothing tracked: the checkout's https remote"    | []                                      | "JPDuchesne/snappy" | "https://github.com/%s"         | "JPDuchesne/snappy"
    "nothing tracked: the checkout's .git remote"     | []                                      | "JPDuchesne/snappy" | "https://github.com/%s.git"     | "JPDuchesne/snappy"
    "nothing tracked: the checkout's ssh remote"      | []                                      | "JPDuchesne/snappy" | "git@github.com:%s.git"         | "JPDuchesne/snappy"
    "a checkout from elsewhere names no GitHub repo"  | []                                      | "JPDuchesne/snappy" | "https://gitlab.com/%s.git"     | nil
  end

  test "an orphan whose _work this account cannot read names no repo: the status reader raises nothing (dev#1065)" do
    Given "a leftover with a job checkout whose git config denies reading"
    skip "chmod is advisory for root" if Process.uid.zero?
    home = Dir.mktmpdir
    leftover = write_download(home, "actions-runner-old")
    config = File.join(leftover, "_work", "snappy", "snappy", ".git", "config")
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, "[remote \"origin\"]\n\turl = https://github.com/JPDuchesne/snappy\n")
    File.chmod(0o000, config)

    When
    orphans = Dev::RunnerDiscovery.new(home: home).orphans

    Then "the orphan is listed, its checkout unknown"
    orphans.map(&:dir) == [leftover]
    orphans.fetch(0).checkout.nil?

    Cleanup
    File.chmod(0o644, config)
  end

  test "an unregistered slot's dir is an orphan once its family is gone, and not while a sibling slot is enrolled" do
    Given "slot 1 unregistered (binaries left), slot 2 still enrolled"
    home = Dir.mktmpdir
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
  end

  private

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

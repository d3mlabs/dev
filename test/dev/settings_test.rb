# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/settings"
require "tmpdir"
require "fileutils"

transform!(RSpock::AST::Transformation)
class Dev::SettingsTest < Minitest::Test
  # Build Settings with hermetic layer paths: both files live in the temp
  # dir, so the machine's real user/system config never leaks into a test.
  def build_settings(dir)
    Dev::Settings.new(
      config_path: File.join(dir, "user", "config.yml"),
      system_config_path: File.join(dir, "system", "config.yml"),
    )
  end

  def write_user(dir, content)
    path = File.join(dir, "user", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def write_system(dir, content)
    path = File.join(dir, "system", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  test "plans_repo reads from the user config file" do
    Given "a user config file declaring the org plans repo"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "plans_repo: d3mlabs/plans\n")
    settings = build_settings(dir)

    Expect
    settings.plans_repo == "d3mlabs/plans"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "DEV_PLANS_REPO overrides the config file" do
    Given "a config file and an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "plans_repo: d3mlabs/plans\n")
    ENV["DEV_PLANS_REPO"] = "acme/plans"
    settings = build_settings(dir)

    Expect
    settings.plans_repo == "acme/plans"

    Cleanup
    ENV.delete("DEV_PLANS_REPO")
    FileUtils.rm_rf(dir)
  end

  test "an unset plans_repo raises with instructions" do
    Given "no config file in either layer"
    dir = Dir.mktmpdir("dev-settings-test-")
    settings = build_settings(dir)

    When "reading the plans repo"
    settings.plans_repo

    Then
    raises Dev::Settings::MissingSettingError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a key falls through to the system config file" do
    Given "only the system layer (an org deployment's file) declares the key"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "plans_repo: d3mlabs/plans\n")
    settings = build_settings(dir)

    Expect
    settings.plans_repo == "d3mlabs/plans"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the user file wins over the system file per key, gitconfig-style" do
    Given "both layers set plans_repo, and only the system layer sets knowledge_repo"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "plans_repo: d3mlabs/plans\nknowledge_repo: d3mlabs/knowledge\n")
    write_user(dir, "plans_repo: personal/plans\n")
    saved_env = ENV.delete("DEV_KNOWLEDGE_REPO")
    settings = build_settings(dir)

    Expect "the user's plans_repo wins while the system knowledge_repo still applies"
    settings.plans_repo == "personal/plans"
    settings.knowledge_repo == "d3mlabs/knowledge"

    Cleanup
    ENV["DEV_KNOWLEDGE_REPO"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "knowledge_repo reads from the config file" do
    Given "a config file declaring the org knowledge repo"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "knowledge_repo: d3mlabs/knowledge\n")
    saved_env = ENV.delete("DEV_KNOWLEDGE_REPO")
    settings = build_settings(dir)

    Expect
    settings.knowledge_repo == "d3mlabs/knowledge"

    Cleanup
    ENV["DEV_KNOWLEDGE_REPO"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "DEV_KNOWLEDGE_REPO overrides the config file" do
    Given "a config file and an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "knowledge_repo: d3mlabs/knowledge\n")
    saved_env = ENV["DEV_KNOWLEDGE_REPO"]
    ENV["DEV_KNOWLEDGE_REPO"] = "acme/knowledge"
    settings = build_settings(dir)

    Expect
    settings.knowledge_repo == "acme/knowledge"

    Cleanup
    saved_env ? ENV["DEV_KNOWLEDGE_REPO"] = saved_env : ENV.delete("DEV_KNOWLEDGE_REPO")
    FileUtils.rm_rf(dir)
  end

  test "an unset knowledge_repo is nil — no org sync is a supported state" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_KNOWLEDGE_REPO")
    settings = build_settings(dir)

    Expect
    settings.knowledge_repo.nil?

    Cleanup
    ENV["DEV_KNOWLEDGE_REPO"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "deployment_formula reads from the system config file (the deployment names itself)" do
    Given "a system config declaring the deployment's own formula"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    saved_env = ENV.delete("DEV_DEPLOYMENT_FORMULA")
    settings = build_settings(dir)

    Expect
    settings.deployment_formula == "d3mlabs/d3mlabs/dev"

    Cleanup
    ENV["DEV_DEPLOYMENT_FORMULA"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "DEV_DEPLOYMENT_FORMULA overrides the config files" do
    Given "a system config and an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "deployment_formula: d3mlabs/d3mlabs/dev\n")
    saved_env = ENV["DEV_DEPLOYMENT_FORMULA"]
    ENV["DEV_DEPLOYMENT_FORMULA"] = "acme/tap/dev"
    settings = build_settings(dir)

    Expect
    settings.deployment_formula == "acme/tap/dev"

    Cleanup
    saved_env ? ENV["DEV_DEPLOYMENT_FORMULA"] = saved_env : ENV.delete("DEV_DEPLOYMENT_FORMULA")
    FileUtils.rm_rf(dir)
  end

  test "an unset deployment_formula is nil — no deployment to self-update is a supported state" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_DEPLOYMENT_FORMULA")
    settings = build_settings(dir)

    Expect
    settings.deployment_formula.nil?

    Cleanup
    ENV["DEV_DEPLOYMENT_FORMULA"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "an empty user value counts as unset per layer — the system value shows through for getter and lookup alike" do
    Given "a user file with an empty plans_repo over a system file with a real one"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, 'plans_repo: ""' + "\n")
    write_system(dir, "plans_repo: d3mlabs/plans\n")
    settings = build_settings(dir)

    Expect "the getter and the dev config view agree on the resolved value"
    settings.plans_repo == "d3mlabs/plans"
    settings.lookup("plans_repo") == ["d3mlabs/plans", :system]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "container_engine reads the per-user engine record" do
    Given "a user config naming the invoking user's container engine"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "container_engine: colima\n")
    saved_env = ENV.delete("DEV_CONTAINER_ENGINE")
    settings = build_settings(dir)

    Expect
    settings.container_engine == "colima"

    Cleanup
    ENV["DEV_CONTAINER_ENGINE"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "an unset container_engine is nil — the bare-docker default is a supported state" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_CONTAINER_ENGINE")
    settings = build_settings(dir)

    Expect
    settings.container_engine.nil?

    Cleanup
    ENV["DEV_CONTAINER_ENGINE"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "lifecycle_runner is the standing runner label, set by `dev config set lifecycle.runner`, overridden by DEV_LIFECYCLE_RUNNER" do
    Given "a user config written through set, then an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_LIFECYCLE_RUNNER")
    settings = build_settings(dir)
    settings.set(Dev::Settings::LIFECYCLE_RUNNER_KEY, "ue-engine-hosted")
    from_file = settings.lifecycle_runner
    ENV["DEV_LIFECYCLE_RUNNER"] = "win64-pool"
    from_env = build_settings(dir).lifecycle_runner

    Expect
    Dev::Settings::LIFECYCLE_RUNNER_KEY == "lifecycle.runner"
    from_file == "ue-engine-hosted"
    from_env == "win64-pool"

    Cleanup
    saved_env ? ENV["DEV_LIFECYCLE_RUNNER"] = saved_env : ENV.delete("DEV_LIFECYCLE_RUNNER")
    FileUtils.rm_rf(dir)
  end

  test "an unset lifecycle_runner is nil — the enrolled runner, or a refusal, decides the remote dispatch" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_LIFECYCLE_RUNNER")
    settings = build_settings(dir)

    Expect
    settings.lifecycle_runner.nil?

    Cleanup
    ENV["DEV_LIFECYCLE_RUNNER"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "#{reader} is the label `dev plan build` dispatches to, read from the layers like every other key (dev#1106)" do
    Given "a system file setting the key, then a user override, then an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete(env_name)
    write_system(dir, "#{key}: org-pool\n")
    from_system = build_settings(dir).public_send(reader)
    settings = build_settings(dir)
    settings.set(key, "my-pool")
    from_file = settings.public_send(reader)
    ENV[env_name] = "env-pool"
    from_env = build_settings(dir).public_send(reader)

    Expect
    Dev::Settings::KNOWN_KEYS.fetch(key) == env_name
    from_system == "org-pool"
    from_file == "my-pool"
    from_env == "env-pool"

    Cleanup
    saved_env ? ENV[env_name] = saved_env : ENV.delete(env_name)
    FileUtils.rm_rf(dir)

    Where
    reader               | key                                     | env_name
    :plan_runner         | Dev::Settings::PLAN_RUNNER_KEY          | "DEV_PLAN_RUNNER"
  end

  test "an unset #{reader} is MissingSettingError naming the key, its ENV and the local way round" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete(env_name)
    settings = build_settings(dir)

    When
    settings.public_send(reader)

    Then
    error = raises(Dev::Settings::MissingSettingError)
    error.message.include?("`#{key}`")
    error.message.include?(env_name)
    error.message.include?("`dev plan build --local`")

    Cleanup
    ENV[env_name] = saved_env if saved_env
    FileUtils.rm_rf(dir)

    Where
    reader               | key                                     | env_name
    :plan_runner         | Dev::Settings::PLAN_RUNNER_KEY          | "DEV_PLAN_RUNNER"
  end

  # plans#139 retired the sub-plan driver, so `plan.driver_runner` names
  # a pool nothing is dispatched to: one release as a reported alias
  # (one-release-alias), dropped the next.
  test "plan.driver_runner set #{label} is an unused alias: reported with its value, its source and why, still a known key; nothing reads it" do
    Given
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_DRIVER_RUNNER")
    write_system(dir, "plan.driver_runner: org-pool\n") if system
    settings = build_settings(dir)
    settings.set(Dev::Settings::PLAN_DRIVER_RUNNER_KEY, "my-pool") if user
    ENV["DEV_PLAN_DRIVER_RUNNER"] = "env-pool" if env

    When
    unused = build_settings(dir).unused_aliases

    Then
    Dev::Settings::KNOWN_KEYS.fetch("plan.driver_runner") == "DEV_PLAN_DRIVER_RUNNER"
    Dev::Settings::DEPRECATED_KEYS.keys == ["plan.driver_runner"]
    !build_settings(dir).respond_to?(:plan_driver_runner)
    unused.map { |alias_found| [alias_found.key, alias_found.env, alias_found.value, alias_found.source] } == reported
    unused.map(&:line) == reported.map do |key, env_name, value, source|
      "#{key} is set to `#{value}` (from #{source}) and unused: a sub-plan is derived from its nodes and never started (plans#139), " \
        "so no driver is dispatched to any pool — remove it (or unset #{env_name}); the key is dropped next release."
    end

    Cleanup
    saved_env ? ENV["DEV_PLAN_DRIVER_RUNNER"] = saved_env : ENV.delete("DEV_PLAN_DRIVER_RUNNER")
    FileUtils.rm_rf(dir)

    Where
    label                    | system | user  | env   | reported
    "nowhere"                | false  | false | false | []
    "in the system file"     | true   | false | false | [["plan.driver_runner", "DEV_PLAN_DRIVER_RUNNER", "org-pool", :system]]
    "in the user file"       | false  | true  | false | [["plan.driver_runner", "DEV_PLAN_DRIVER_RUNNER", "my-pool", :user]]
    "in the environment"     | false  | false | true  | [["plan.driver_runner", "DEV_PLAN_DRIVER_RUNNER", "env-pool", :env]]
    "in every layer at once" | true   | true  | true  | [["plan.driver_runner", "DEV_PLAN_DRIVER_RUNNER", "env-pool", :env]]
  end

  test "plan_jobs is this machine's cap on concurrent local passes, read from the layers like every other key, DEV_PLAN_JOBS over the file (dev#1153)" do
    Given "a user file setting the key through set, then an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_JOBS")
    settings = build_settings(dir)
    settings.set(Dev::Settings::PLAN_JOBS_KEY, "2")
    from_file = settings.plan_jobs
    ENV["DEV_PLAN_JOBS"] = "4"
    from_env = build_settings(dir).plan_jobs

    Expect
    Dev::Settings::PLAN_JOBS_KEY == "plan.jobs"
    Dev::Settings::KNOWN_KEYS.fetch("plan.jobs") == "DEV_PLAN_JOBS"
    from_file == 2
    from_env == 4

    Cleanup
    saved_env ? ENV["DEV_PLAN_JOBS"] = saved_env : ENV.delete("DEV_PLAN_JOBS")
    FileUtils.rm_rf(dir)
  end

  test "a plan.jobs written as a YAML integer reads as the count" do
    Given "a user file with a bare integer, as a hand edit writes it"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_JOBS")
    write_user(dir, "plan.jobs: 3\n")

    Expect
    build_settings(dir).plan_jobs == 3

    Cleanup
    ENV["DEV_PLAN_JOBS"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "an unset plan_jobs is nil — no cap, every ready node runs" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_JOBS")

    Expect
    build_settings(dir).plan_jobs.nil?

    Cleanup
    ENV["DEV_PLAN_JOBS"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "a plan.jobs of #{value.inspect} is refused at load as a typed error naming the key, the value and the layer" do
    Given "the value in the user file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_JOBS")
    write_user(dir, "plan.jobs: #{value}\n")
    settings = build_settings(dir)

    When "reading it"
    settings.plan_jobs

    Then
    error = raises Dev::Settings::InvalidSettingError
    error.message == "plan.jobs is `#{value}` (from user); it must be a positive count."

    Cleanup
    ENV["DEV_PLAN_JOBS"] = saved_env if saved_env
    FileUtils.rm_rf(dir)

    Where
    value | _
    "0"   | nil
    "-1"  | nil
    "two" | nil
    "1.5" | nil
  end

  test "plan_watch_tick is this machine's tick between a watching driver's re-derivations, read from the layers like every other key, " \
       "DEV_PLAN_WATCH_TICK over the user file over the system file (dev#1250)" do
    Given "a system file, then the key set through set, then an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_WATCH_TICK")
    write_system(dir, "plan.watch_tick: 90\n")
    from_system = build_settings(dir).plan_watch_tick
    settings = build_settings(dir)
    settings.set(Dev::Settings::PLAN_WATCH_TICK_KEY, "45")
    from_file = settings.plan_watch_tick
    ENV["DEV_PLAN_WATCH_TICK"] = "7"
    from_env = build_settings(dir).plan_watch_tick

    Expect
    Dev::Settings::PLAN_WATCH_TICK_KEY == "plan.watch_tick"
    Dev::Settings::KNOWN_KEYS.fetch("plan.watch_tick") == "DEV_PLAN_WATCH_TICK"
    from_system == 90
    from_file == 45
    from_env == 7

    Cleanup
    saved_env ? ENV["DEV_PLAN_WATCH_TICK"] = saved_env : ENV.delete("DEV_PLAN_WATCH_TICK")
    FileUtils.rm_rf(dir)
  end

  test "an unset plan_watch_tick is thirty seconds" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_WATCH_TICK")

    Expect
    Dev::Settings::DEFAULT_PLAN_WATCH_TICK == 30
    build_settings(dir).plan_watch_tick == 30

    Cleanup
    ENV["DEV_PLAN_WATCH_TICK"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "a plan.watch_tick of #{value.inspect} is refused at load as the typed error plan.jobs raises, naming the key, the value and the layer" do
    Given "the value in the user file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_WATCH_TICK")
    write_user(dir, "plan.watch_tick: #{value}\n")
    settings = build_settings(dir)

    When "reading it"
    settings.plan_watch_tick

    Then
    error = raises Dev::Settings::InvalidSettingError
    error.message == "plan.watch_tick is `#{value}` (from user); it must be a positive count of seconds."

    Cleanup
    ENV["DEV_PLAN_WATCH_TICK"] = saved_env if saved_env
    FileUtils.rm_rf(dir)

    Where
    value | _
    "0"   | nil
    "-5"  | nil
    "1m"  | nil
    "2.5" | nil
  end

  test "plan_driver is the login a plan driver on this machine drives as, read from the layers like every other key, " \
       "DEV_PLAN_DRIVER over the user file over the system file (plans#139, dev#1293)" do
    Given "a system file, then the key set through set, then an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_DRIVER")
    write_system(dir, "plan.driver: d3mlabs-buildhost\n")
    from_system = build_settings(dir).plan_driver
    settings = build_settings(dir)
    settings.set(Dev::Settings::PLAN_DRIVER_KEY, "JPDuchesne")
    from_file = settings.plan_driver
    ENV["DEV_PLAN_DRIVER"] = "relay"
    from_env = build_settings(dir).plan_driver

    Expect
    Dev::Settings::PLAN_DRIVER_KEY == "plan.driver"
    Dev::Settings::KNOWN_KEYS.fetch("plan.driver") == "DEV_PLAN_DRIVER"
    from_system == "d3mlabs-buildhost"
    from_file == "JPDuchesne"
    from_env == "relay"

    Cleanup
    saved_env ? ENV["DEV_PLAN_DRIVER"] = saved_env : ENV.delete("DEV_PLAN_DRIVER")
    FileUtils.rm_rf(dir)
  end

  test "an unset plan_driver is nil: the driver's token stands in, or refuses, where the setting is read" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_DRIVER")

    Expect
    build_settings(dir).plan_driver.nil?

    Cleanup
    ENV["DEV_PLAN_DRIVER"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "plan_split_hold is whether `split --apply` holds an unheld plan, read from the layers like every other key, " \
       "DEV_PLAN_SPLIT_HOLD over the user file over the system file (dev#1261)" do
    Given "a system file, then the key set through set, then an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_SPLIT_HOLD")
    write_system(dir, "plan.split_hold: false\n")
    from_system = build_settings(dir).plan_split_hold
    settings = build_settings(dir)
    settings.set(Dev::Settings::PLAN_SPLIT_HOLD_KEY, "true")
    from_file = settings.plan_split_hold
    ENV["DEV_PLAN_SPLIT_HOLD"] = "false"
    from_env = build_settings(dir).plan_split_hold

    Expect
    Dev::Settings::PLAN_SPLIT_HOLD_KEY == "plan.split_hold"
    Dev::Settings::KNOWN_KEYS.fetch("plan.split_hold") == "DEV_PLAN_SPLIT_HOLD"
    from_system == false
    from_file == true
    from_env == false

    Cleanup
    saved_env ? ENV["DEV_PLAN_SPLIT_HOLD"] = saved_env : ENV.delete("DEV_PLAN_SPLIT_HOLD")
    FileUtils.rm_rf(dir)
  end

  test "an unset plan_split_hold is true: the apply holds" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_SPLIT_HOLD")

    Expect
    build_settings(dir).plan_split_hold == true

    Cleanup
    ENV["DEV_PLAN_SPLIT_HOLD"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "a plan.split_hold written as a YAML boolean reads as the flag — a `false` is a value set, not an unset" do
    Given "a user file with a bare boolean, as a hand edit writes it"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_SPLIT_HOLD")
    write_user(dir, "plan.split_hold: #{written}\n")

    Expect
    build_settings(dir).plan_split_hold == expected
    build_settings(dir).lookup(Dev::Settings::PLAN_SPLIT_HOLD_KEY) == [written, :user]

    Cleanup
    ENV["DEV_PLAN_SPLIT_HOLD"] = saved_env if saved_env
    FileUtils.rm_rf(dir)

    Where
    written | expected
    "false" | false
    "true"  | true
  end

  test "a plan.split_hold of #{value.inspect} is refused at load as the typed error plan.jobs raises, naming the key, the value and the layer" do
    Given "the value in the user file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_PLAN_SPLIT_HOLD")
    write_user(dir, "plan.split_hold: #{value}\n")
    settings = build_settings(dir)

    When "reading it"
    settings.plan_split_hold

    Then
    error = raises Dev::Settings::InvalidSettingError
    error.message == "plan.split_hold is `#{value}` (from user); it must be `true` or `false`."

    Cleanup
    ENV["DEV_PLAN_SPLIT_HOLD"] = saved_env if saved_env
    FileUtils.rm_rf(dir)

    Where
    value   | _
    "maybe" | nil
    "1"     | nil
    "0"     | nil
    "held"  | nil
  end

  test "engine_resources defaults to enforce and reads the layers like every other key" do
    Given "an engine_resources value in one layer"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_ENGINE_RESOURCES")
    write_user(dir, user) if user
    ENV["DEV_ENGINE_RESOURCES"] = env if env
    settings = build_settings(dir)

    Expect
    settings.engine_resources == expected

    Cleanup
    ENV.delete("DEV_ENGINE_RESOURCES")
    ENV["DEV_ENGINE_RESOURCES"] = saved_env if saved_env
    FileUtils.rm_rf(dir)

    Where
    user                        | env    | expected
    nil                         | nil    | "enforce"
    "engine_resources: warn\n"  | nil    | "warn"
    "engine_resources: warn\n"  | "enforce" | "enforce"
    nil                         | "warn" | "warn"
  end

  test "an engine_resources value outside enforce/warn is a typed error naming the layer it came from" do
    Given "a misspelt user value"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_ENGINE_RESOURCES")
    write_user(dir, "engine_resources: ignore\n")
    settings = build_settings(dir)

    When "reading it"
    settings.engine_resources

    Then
    error = raises Dev::Settings::InvalidSettingError
    error.message.include?("`ignore`")
    error.message.include?("from user")
    error.message.include?("enforce, warn")

    Cleanup
    ENV["DEV_ENGINE_RESOURCES"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "system_config_path is exposed for the host converge to find the deployment payload" do
    Given "hermetic settings"
    dir = Dir.mktmpdir("dev-settings-test-")
    settings = build_settings(dir)

    Expect
    settings.system_config_path == File.join(dir, "system", "config.yml")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "default_org reads from the user config file" do
    Given "a user config declaring the default GitHub org"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "default_org: d3mlabs\n")
    saved_env = ENV.delete("DEV_DEFAULT_ORG")
    settings = build_settings(dir)

    Expect
    settings.default_org == "d3mlabs"

    Cleanup
    ENV["DEV_DEFAULT_ORG"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  test "DEV_DEFAULT_ORG overrides the config files" do
    Given "a user config and an ENV override"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_user(dir, "default_org: d3mlabs\n")
    saved_env = ENV["DEV_DEFAULT_ORG"]
    ENV["DEV_DEFAULT_ORG"] = "acme"
    settings = build_settings(dir)

    Expect
    settings.default_org == "acme"

    Cleanup
    saved_env ? ENV["DEV_DEFAULT_ORG"] = saved_env : ENV.delete("DEV_DEFAULT_ORG")
    FileUtils.rm_rf(dir)
  end

  test "an unset default_org is nil — explicit <org>/<repo> targets are a supported state" do
    Given "no config file"
    dir = Dir.mktmpdir("dev-settings-test-")
    saved_env = ENV.delete("DEV_DEFAULT_ORG")
    settings = build_settings(dir)

    Expect
    settings.default_org.nil?

    Cleanup
    ENV["DEV_DEFAULT_ORG"] = saved_env if saved_env
    FileUtils.rm_rf(dir)
  end

  # A brew prefix in a tmp dir: `<prefix>/bin/brew` executable, as a real
  # install leaves it.
  def brew_prefix_in(dir, *segments)
    File.join(dir, *segments).tap do |prefix|
      FileUtils.mkdir_p(File.join(prefix, "bin"))
      File.write(File.join(prefix, "bin", "brew"), "")
      FileUtils.chmod(0o755, File.join(prefix, "bin", "brew"))
    end
  end

  # dev#568: the box's shape — a job without a login shell exports no
  # HOMEBREW_PREFIX, and /usr/local (present on this test host as on every
  # Linux one) is not where brew is. Installed dev runs from a keg, and the
  # keg names its prefix — ahead of any brew the host also has.
  test "with HOMEBREW_PREFIX unset the brew prefix is the one whose Cellar holds dev's keg — by keg path or opt link — ahead of a standard prefix with brew" do
    Given "a Linuxbrew-shaped prefix holding dev's keg and its opt link, another prefix with a brew, and no HOMEBREW_PREFIX"
    dir = Dir.mktmpdir("dev-settings-test-")
    prefix = File.join(dir, "home", "linuxbrew", ".linuxbrew")
    keg = File.join(prefix, "Cellar", "dev-core", "0.8.9")
    other = brew_prefix_in(dir, "usr", "local")
    FileUtils.mkdir_p([File.join(keg, "libexec", "dev", "lib"), File.join(prefix, "opt")])
    File.symlink(File.join("..", "Cellar", "dev-core", "0.8.9"), File.join(prefix, "opt", "dev-core"))
    saved = ENV.delete("HOMEBREW_PREFIX")

    Expect "the prefix dev is installed under, by either path"
    Dev::Settings.brew_prefix(root: File.join(keg, "libexec", "dev"), standard_prefixes: [other]) == File.realpath(prefix)
    Dev::Settings.brew_prefix(root: File.join(prefix, "opt", "dev-core", "libexec", "dev"), standard_prefixes: [other]) == File.realpath(prefix)

    Cleanup
    ENV["HOMEBREW_PREFIX"] = saved if saved
    FileUtils.rm_rf(dir)
  end

  # A source checkout runs from no keg, but the machine's brew is still where
  # the org's system layer lives: a developer in a non-login shell (tmux, a
  # remote editor) must see the same `knowledge_repo` and `deployment_formula`
  # a login shell does. The old probe took the first standard prefix that
  # *existed* — `/usr/local` on every Linux host; the fact that places brew
  # is `<prefix>/bin/brew`.
  test "a source checkout resolves the standard prefix holding bin/brew — not one merely present — and nil when none does" do
    Given "a checkout, a present-but-brewless /usr/local, a /opt/homebrew with brew, and no HOMEBREW_PREFIX"
    dir = Dir.mktmpdir("dev-settings-test-")
    checkout = File.join(dir, "src", "dev")
    brewless = File.join(dir, "usr", "local")
    homebrew = brew_prefix_in(dir, "opt", "homebrew")
    FileUtils.mkdir_p([checkout, brewless])
    saved = ENV.delete("HOMEBREW_PREFIX")

    Expect "the prefix with brew, skipping the brewless one that sorts first; nil with only brewless prefixes"
    Dev::Settings.brew_prefix(root: checkout, standard_prefixes: [brewless, homebrew]) == homebrew
    Dev::Settings.brew_prefix(root: checkout, standard_prefixes: [brewless, File.join(dir, "missing")]).nil?

    Cleanup
    ENV["HOMEBREW_PREFIX"] = saved if saved
    FileUtils.rm_rf(dir)
  end

  test "the standard prefixes are brew's supported install locations: Apple Silicon, Intel mac, Linuxbrew" do
    Expect
    Dev::Settings::STANDARD_BREW_PREFIXES == ["/opt/homebrew", "/usr/local", "/home/linuxbrew/.linuxbrew"]
  end

  test "HOMEBREW_PREFIX overrides the keg-derived prefix and names the system layer under it; an empty one counts as unset" do
    Given "a keg root under one prefix and HOMEBREW_PREFIX naming another; then an empty HOMEBREW_PREFIX"
    dir = Dir.mktmpdir("dev-settings-test-")
    keg_root = File.join(dir, "Cellar", "dev-core", "0.8.9", "libexec", "dev")
    named = File.join(dir, "named")
    FileUtils.mkdir_p([keg_root, named])
    saved = ENV["HOMEBREW_PREFIX"]
    ENV["HOMEBREW_PREFIX"] = named
    overridden = Dev::Settings.brew_prefix(root: keg_root)
    system_path = Dev::Settings.new(config_path: File.join(dir, "u.yml")).system_config_path
    ENV["HOMEBREW_PREFIX"] = ""
    derived = Dev::Settings.brew_prefix(root: keg_root)

    Expect "the named prefix, the system layer under it, and the keg's prefix once the override is empty"
    overridden == named
    system_path == File.join(named, "etc", "dev", "config.yml")
    derived == File.realpath(dir)

    Cleanup
    saved ? ENV["HOMEBREW_PREFIX"] = saved : ENV.delete("HOMEBREW_PREFIX")
    FileUtils.rm_rf(dir)
  end

  test "agent.provider resolves through the layers — ENV over the user file over the system file — and is a known key for `dev config`" do
    Given "the deployment naming one provider, the user file another, then ENV a third"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "agent.provider: cursor\n")
    settings = build_settings(dir)
    from_system = settings.agent_provider
    write_user(dir, "agent.provider: codex\n")
    from_user = build_settings(dir).agent_provider
    ENV["DEV_AGENT_PROVIDER"] = "claude"
    from_env = build_settings(dir).agent_provider

    Expect
    from_system == "cursor"
    from_user == "codex"
    from_env == "claude"
    Dev::Settings::KNOWN_KEYS["agent.provider"] == "DEV_AGENT_PROVIDER"
    Dev::Settings::KNOWN_KEYS["agent.models.default"] == "DEV_AGENT_MODELS_DEFAULT"

    Cleanup
    ENV.delete("DEV_AGENT_PROVIDER")
    FileUtils.rm_rf(dir)
  end

  test "an unset agent.provider is nil, not an error: no agent to run is a state the verb reports" do
    Given
    dir = Dir.mktmpdir("dev-settings-test-")

    Expect
    build_settings(dir).agent_provider.nil?
    build_settings(dir).deployment_agent_provider.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "deployment_agent_provider is the system layer's alone, whatever the user file or ENV say" do
    Given
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "agent.provider: cursor\n")
    write_user(dir, "agent.provider: codex\n")
    ENV["DEV_AGENT_PROVIDER"] = "claude"

    Expect
    build_settings(dir).deployment_agent_provider == "cursor"

    Cleanup
    ENV.delete("DEV_AGENT_PROVIDER")
    FileUtils.rm_rf(dir)
  end

  test "agent.providers merges the system file's custom rows under the user file's, by name; neither layer declaring any is empty" do
    Given "a system row and two user rows, one of them shadowing the system's"
    dir = Dir.mktmpdir("dev-settings-test-")
    write_system(dir, "agent.providers:\n  acme:\n    command: [acme, acp]\n    install: brew install acme\n  shared:\n    command: [shared-sys]\n    install: sys\n")
    write_user(dir, "agent.providers:\n  shared:\n    command: [shared-user]\n    install: user\n  mine:\n    command: [mine]\n    install: npm i -g mine\n")
    rows = build_settings(dir).agent_providers
    empty = build_settings(Dir.mktmpdir("empty-", dir)).agent_providers

    Expect
    rows.keys.sort == %w[acme mine shared]
    rows["shared"]["command"] == ["shared-user"]
    rows["acme"]["install"] == "brew install acme"
    empty == {}

    Cleanup
    FileUtils.rm_rf(dir)
  end
end

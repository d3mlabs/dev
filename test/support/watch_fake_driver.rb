# typed: false
# frozen_string_literal: true

# A watcher as a process of its own, for the tests that kill or signal
# one (dev#1161): it starts the fake driver (fake_plan_driver.rb, beside
# this file) the way `build --local` starts the real one —
# `DriverProcess.spawn`, the builds root on its environment — and
# follows it off a terminal with `DriverWatcher`, the log on stdout,
# exiting as the driver did. Arguments: the scenario directory, the
# builds root, the dispatch id.
require "bundler/setup"
$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
$LOAD_PATH.unshift(File.expand_path("..", __dir__))
require "sorbet-runtime"
require "pathname"
require "dev/ui"
require "dev/plan/board_acts"
require "dev/plan/build_records"
require "dev/plan/driver_process"
require "dev/plan/driver_watcher"
require "support/fake_plan_issues"
require "support/fake_plan_store"

scenario, root, id = ARGV
records = Dev::Plan::BuildRecords.new(root: Pathname(root))
driver = Dev::Plan::DriverProcess.spawn(
  argv: [RbConfig.ruby, File.expand_path("fake_plan_driver.rb", __dir__), scenario, "plan", "build-driver", "d3mlabs/demo#1", "--record", id],
  env: { Dev::Plan::BuildRecords::DIR_ENV => root },
  dir: records.dir(id),
  chdir: Pathname(Dir.pwd),
)
# Off a terminal no board sits, so no key acts: the fake port behind the acts is never asked.
watcher = Dev::Plan::DriverWatcher.new(
  driver: driver, records: records, id: id, acts: Dev::Plan::BoardActs.new(issues: FakePlanIssues.new, store: FakePlanStore.new), ui: Dev::NoUi.new(out: $stdout),
  out: $stdout, err: $stderr, screen: nil, json: false,
)
exit(watcher.run.exitstatus)

# typed: false
# frozen_string_literal: true

DEV_ROOT = File.expand_path("..", __dir__) unless defined?(DEV_ROOT)
$LOAD_PATH.unshift(File.join(DEV_ROOT, "lib")) unless $LOAD_PATH.include?(File.join(DEV_ROOT, "lib"))

require "sorbet-runtime"
require "dev"

# Minitest (load before mocha so MiniTest constant is available)
begin
  require "rubygems"
  gem "minitest"
rescue Gem::LoadError
  # do nothing
end

require "minitest"
MiniTest = Minitest # mocha/minitest expects the old name
require "minitest/spec"
require "minitest/mock"
require "mocha/minitest"
require "support/sorbet_helper"
require "support/provisioning_guard_helper"
require "support/host_probe_guard_helper"
require "support/parsed_args_helper"
require "support/value_semantics_assertions"
require "support/exit_statuses"
require "support/http_responses"
require "support/ignore_symbol_frozen_warning"
require "support/tmpdir_guard"
require "minitest/hell" if ENV["MT_HELL"]

# Every temp dir of the run under one scratch dir (dev#1271): `TMPDIR`
# is pointed at it before the first `Dir.mktmpdir`, a test that leaves
# an entry there fails by name, and the run's end removes the dir whole.
TmpdirGuard.arm

# Arm the provisioning kill-switch for every test process (dev#208): a test
# that reaches a real install seam (brew install) without stubbing the
# boundary fails fast with ProvisioningGuard::ForbiddenError instead of
# installing on the developer's machine. Tests that drive a
# seam themselves lift it via ProvisioningGuardHelper.
ENV[Dev::ProvisioningGuard::ENV_VAR] = "1"
# And the host-probe kill-switch: a platform seam's default (`for_host`)
# answers per machine, so a test that reaches one is green here and red on
# the box, or the reverse. Armed, it fails on every host naming the seam to
# inject.
ENV[Dev::HostProbeGuard::ENV_VAR] = "1"
# And the data root: a store built without one resolves to the developer's
# real data root, and a gc test that forgets to inject a fixture would reap
# it. Every default lands in a scratch root for the process instead —
# under the scratch dir, kept for the run.
require "tmpdir"
ENV[Dev::ColdRoot::ENV_VAR] = Dir.mktmpdir("dev-test-data-root-")
TmpdirGuard.keep(ENV.fetch(Dev::ColdRoot::ENV_VAR))
Minitest::Test.include(TmpdirGuard)
Minitest::Test.include(ProvisioningGuardHelper)
Minitest::Test.include(HostProbeGuardHelper)
Minitest::Test.include(ParsedArgsHelper)
Minitest::Test.include(ValueSemanticsAssertions)
Minitest::Test.include(ExitStatuses)
Minitest::Test.include(HttpResponses)

# Minitest Reporters (optional; rspock uses RakeRerunReporter)
begin
  require "minitest/reporters"
  # require "minitest/reporters/rake_rerun_reporter"
  # Minitest::Reporters.use!([Minitest::Reporters::RakeRerunReporter.new])
  Minitest::Reporters.use!(Minitest::Reporters::DefaultReporter.new(color: true))
rescue LoadError
  # minitest-reporters not installed
end

# Ignores string frozen warnings
Warning.extend(IgnoreSymbolFrozenWarning)

Minitest.autorun

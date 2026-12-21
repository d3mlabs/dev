# typed: strict
# frozen_string_literal: true

require "dev/coverage/coverage_report"
require "dev/coverage/lcov_reader"
require "dev/coverage/patch"
require "dev/coverage/diff_base"
require "dev/coverage/git_patch"
require "dev/coverage/report_scope"
require "dev/coverage/declaration"
require "dev/coverage/patch_coverage"
require "dev/coverage/gate"
require "dev/coverage/accessor"

module Dev
  # `dev coverage`: the patch-coverage gate — every line a branch adds or
  # changes ran under a test — computed here from the report `dev test`
  # wrote and the diff against the branch's base, the same way at a
  # terminal and as a step of the CI job. The producer half is the
  # ecosystem's (SimpleCov with simplecov-lcov, `llvm-cov export
  # -format=lcov`); this module is the consumer half, ecosystem-free:
  # CoverageReport is what any report reduces to (LcovReader reads the
  # one format every producer emits), Patch is what the diff adds,
  # ReportScope says which report judges which paths, Gate joins them
  # into a PatchCoverage, and Accessor is the verb's surface. See
  # Dev::Coverage::Accessor for what it prints and when it fails.
  module Coverage
  end
end

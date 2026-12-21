# typed: false
# frozen_string_literal: true

# Entry point when running tests (-r test_loader). Follows RSpock convention: load path, rspock, pry, then ASTTransform.
# test_helper is required by each test file and provides minitest.

# SimpleCov must start before any application code loads so every file is tracked.
require "simplecov"
require "simplecov-lcov"

# HTML for local browsing; LCOV for `dev coverage`, which reads one report
# at coverage/lcov.info (docs/coverage.md) — the default path of dev.yml's
# `coverage:` key, so this repo declares none.
SimpleCov::Formatter::LcovFormatter.config do |config|
  config.report_with_single_file = true
  config.single_report_path = "coverage/lcov.info"
end

SimpleCov.start do
  skip("/test/")
  formatter SimpleCov::Formatter::MultiFormatter.new([
    SimpleCov::Formatter::HTMLFormatter,
    SimpleCov::Formatter::LcovFormatter,
  ])
end

# simplecov/sorbet skips type-level Sorbet constructs (sig blocks,
# T.type_alias, T.absurd) so they never read as coverage misses.
require "simplecov/sorbet"

DEV_ROOT = File.expand_path("..", __dir__)
$LOAD_PATH.unshift(File.join(DEV_ROOT, "lib")) unless $LOAD_PATH.include?(File.join(DEV_ROOT, "lib"))

require "rspock"

# Pry
# NOTE: Must be loaded before ASTTransform.install, otherwise we get a bunch of require_relative errors
require 'pry'

ASTTransform.install

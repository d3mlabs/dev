#!/bin/sh
# Use PATH ruby (rbenv) if >= 3.1, fall back to Homebrew Ruby for bootstrapping.
# dev uses Ruby 3.1+ syntax (e.g. hash literal value omission).
if command -v ruby >/dev/null 2>&1; then
  if ruby -e 'exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.1") ? 0 : 1)' 2>/dev/null; then
    exec ruby -x "$0" "$@"
  fi
fi
if command -v brew >/dev/null 2>&1; then
  brew_ruby="$(brew --prefix ruby 2>/dev/null)/bin/ruby"
  if [ -x "$brew_ruby" ]; then
    exec "$brew_ruby" -x "$0" "$@"
  fi
fi
echo "dev: no ruby found. Install rbenv and a Ruby version, or brew install ruby." >&2
exit 1

#!ruby
# frozen_string_literal: true

# Records what GitHub answers the plan store's queries — the cost
# included — as the fixtures the cost test pins (plans#136, *The read
# budget* in docs/agents.md). Run it after changing a page size, with
# `gh` authenticated as a login that reads the three refs:
#
#   bin/record-plan-queries.rb [--plan owner/repo#n] [--leaf owner/repo#n] [--overflow owner/repo#n]
#                              [--rework owner/repo#n] [--only kind,kind]
#
# `--plan` is read by the plan query, `--leaf` by the leaf query,
# `--overflow` — a plan with more sub-issues than one page — by the plan
# query for its first page's cursor and then by the sub-issue page query
# from it; the first page is printed, not kept (a plan that large is
# most of a megabyte). `--rework` is a PR — one a pass committed to, with
# comments — read by the rework query (dev#1338). `--only` records the
# kinds named and leaves the other fixtures as they are. Each fixture
# under test/fixtures/plan/ holds the request as sent and the response
# as returned, verbatim.

ENV["PATH"] = "#{File.dirname(RbConfig.ruby)}:#{ENV['PATH']}"

DEV_ROOT = File.expand_path("..", __dir__)
$LOAD_PATH.unshift(File.join(DEV_ROOT, "lib")) unless $LOAD_PATH.include?(File.join(DEV_ROOT, "lib"))

ENV["BUNDLE_GEMFILE"] ||= File.join(DEV_ROOT, "Gemfile")
require "bundler/setup"

require "json"
require "open3"
require "optparse"
require "sorbet-runtime"
require "dev/plan"

FIXTURES = File.join(DEV_ROOT, "test", "fixtures", "plan")
DEFAULTS = { plan: "d3mlabs/plans#136", leaf: "d3mlabs/dev#1247", overflow: "d3mlabs/plans#50", rework: "d3mlabs/dev#1172" }.freeze

class NotOverflowingError < StandardError; end
class UnknownKindError < StandardError; end

# @param ref [Dev::Plan::IssueRef]
# @return [Hash] the query's variables
def variables(ref)
  owner, name = ref.owner_repo.split("/", 2)
  { "owner" => owner, "name" => name, "number" => ref.number }
end

# Send one query through gh, as the store does.
#
# @return [Hash] the fixture: when, the command, the request, the response
def record(query, variables)
  payload = JSON.generate("query" => query, "variables" => variables)
  out, err, status = Open3.capture3("gh", "api", "graphql", "--input", "-", stdin_data: payload)
  raise "gh api graphql failed: #{err.strip}" unless status.success?

  {
    "captured_at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
    "command" => "gh api graphql --input -",
    "request" => { "query" => query, "variables" => variables },
    "response" => JSON.parse(out),
  }
end

# @param name [String] the fixture's basename
# @param fixture [Hash]
def keep(name, fixture)
  path = File.join(FIXTURES, "#{name}.json")
  File.write(path, "#{JSON.pretty_generate(fixture)}\n")
  puts "#{name}: cost #{fixture.dig("response", "data", "rateLimit", "cost")} → #{path}"
end

refs = DEFAULTS.dup
only = DEFAULTS.keys
OptionParser.new do |parser|
  parser.banner = "Usage: bin/record-plan-queries.rb [--plan REF] [--leaf REF] [--overflow REF] [--rework REF] [--only KIND,KIND]"
  DEFAULTS.each_key do |kind|
    parser.on("--#{kind} REF", "owner/repo#n (default #{DEFAULTS.fetch(kind)})") { |ref| refs[kind] = ref }
  end
  parser.on("--only KINDS", Array, "record these kinds alone (#{DEFAULTS.keys.join(", ")})") do |kinds|
    only = kinds.map do |kind|
      raise UnknownKindError, "#{kind}: not one of #{DEFAULTS.keys.join(", ")}" unless DEFAULTS.key?(kind.to_sym)

      kind.to_sym
    end
  end
end.parse!

store = Dev::Plan::GitHubStore
parsed = refs.transform_values { |text| Dev::Plan::IssueRef.parse(text, default_repo: DEFAULTS.fetch(:plan).split("#", 2).fetch(0)) }

keep("plan", record(store::PLAN_QUERY, variables(parsed.fetch(:plan)))) if only.include?(:plan)
keep("leaf", record(store::LEAF_QUERY, variables(parsed.fetch(:leaf)))) if only.include?(:leaf)
keep("rework", record(store::REWORK_QUERY, variables(parsed.fetch(:rework)))) if only.include?(:rework)

if only.include?(:overflow)
  first_page = record(store::PLAN_QUERY, variables(parsed.fetch(:overflow)))
  page_info = first_page.dig("response", "data", "repository", "issue", "subIssues", "pageInfo")
  unless page_info.fetch("hasNextPage")
    raise NotOverflowingError, "#{refs.fetch(:overflow)} fits one page of #{store::SUB_ISSUES_PAGE} sub-issues — name a larger plan with --overflow"
  end

  puts "#{refs.fetch(:overflow)}'s first page: cost #{first_page.dig("response", "data", "rateLimit", "cost")} (not kept)"
  keep("sub_issues_page", record(store::SUB_ISSUES_QUERY, variables(parsed.fetch(:overflow)).merge("after" => page_info.fetch("endCursor"))))
end

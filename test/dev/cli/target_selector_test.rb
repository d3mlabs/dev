# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/target_selector"
require "dev/cli/flag_vocabulary"
require "dev/cli/command"
require "dev/lifecycle"
require "support/lifecycle_fixtures"

transform!(RSpock::AST::Transformation)
class Dev::Cli::TargetSelectorTest < Minitest::Test
  include LifecycleFixtures

  # A node declaring exactly the selector's flags, so the words parse the
  # way a verb's argv does.
  class SelectingVerb < Dev::Cli::LifecycleCommand
    Env = type_member { { fixed: String } }

    def desc
      "selects"
    end

    def flags
      Dev::Cli::TargetSelector::FLAGS
    end

    def before(args:, context:)
      Dev::Cli::Dispatch::Outcome::Done.new
    end

    def seam(env, context:); end

    def after(env, context:); end
  end

  def selector(declarations = all_declarations)
    Dev::Cli::TargetSelector.new(declarations:)
  end

  def select(*words, declarations: all_declarations, &narrow)
    selector(declarations).select(parsed_args(SelectingVerb.new, words), &narrow)
  end

  test "#{words.inspect} selects #{expected}: the name leaves exactly one target" do
    Expect
    select(*words).name == expected

    Where
    words                                | expected
    ["cellbound-3d-linux64-release"]     | "cellbound-3d-linux64-release"
    ["cellbound-3d-win64-dev"]           | "cellbound-3d-win64-dev"
    # the one target the declaration has: the partial name is the full name
    ["cellbound-3d-steamworks"]          | "cellbound-3d-steamworks-win64-release"
    ["cellbound-3d-steamworks-release"]  | "cellbound-3d-steamworks-win64-release"
    ["rspock"]                           | "rspock"
  end

  test "bare selects the one target of a single-target project; nothing was chosen" do
    Expect
    select(declarations: [gem_declaration]).name == "rspock"
    select(declarations: [steamworks_declaration]).name == "cellbound-3d-steamworks-win64-release"
  end

  test "#{words.inspect} is refused as ambiguous, listing what it admits: dev never picks between two targets" do
    When
    select(*words)

    Then
    error = raises(Dev::Cli::TargetSelector::AmbiguousTargetError)
    error.message.include?(lead)
    admitted.all? { |name| error.message.include?(name) }
    error.message.include?("name one")

    Where
    words                       | lead                                      | admitted
    []                          | "the project declares 8 targets"          | ["cellbound-3d-win64-dev", "cellbound-3d-server-linux64-release", "rspock"]
    ["cellbound-3d"]            | "'cellbound-3d' admits 4 targets"         | ["cellbound-3d-win64-dev", "cellbound-3d-linux64-release"]
    ["cellbound-3d-release"]    | "'cellbound-3d-release' admits 2 targets" | ["cellbound-3d-win64-release", "cellbound-3d-linux64-release"]
    ["cellbound-3d-linux64"]    | "'cellbound-3d-linux64' admits 2 targets" | ["cellbound-3d-linux64-dev", "cellbound-3d-linux64-release"]
  end

  test "the verb narrows the candidates before the one-value rule: a filter that leaves one selects it" do
    When "the client's release targets narrowed to linux64; bare narrowed to one declaration; a narrowing that leaves several"
    linux = select("cellbound-3d-release") { |candidates| candidates.select { |target| target.platform == PLATFORM::Linux64 } }
    gem = select { |candidates| candidates.select { |target| target.declaration == gem_declaration } }
    error = assert_raises(Dev::Cli::TargetSelector::AmbiguousTargetError) do
      select("cellbound-3d") { |candidates| candidates.select { |target| target.config == CONFIG::Release } }
    end

    Then
    linux == target("cellbound-3d-linux64-release")
    gem == target("rspock")
    error.message.include?("'cellbound-3d' admits 2 targets")
    error.message.include?("cellbound-3d-win64-release")
    !error.message.include?("cellbound-3d-win64-dev")
  end

  test "#candidates is every target the name admits, in declaration order; bare is every declared target" do
    Expect
    selector.candidates(parsed_args(SelectingVerb.new, ["cellbound-3d-release"])).map(&:name) ==
      ["cellbound-3d-win64-release", "cellbound-3d-linux64-release"]
    selector.candidates(parsed_args(SelectingVerb.new, [])).size == 8
    selector.candidates(parsed_args(SelectingVerb.new, [])).first == target("cellbound-3d-win64-dev")
    selector.candidates(parsed_args(SelectingVerb.new, [])).last == target("rspock")
  end

  test "the selector has no flags of its own: the name is the one way to say which target" do
    Expect
    Dev::Cli::TargetSelector::FLAGS == []
    selector.declarations == all_declarations
    selector.positional.name == "target"
    selector.positional.optional?
    selector.positional.desc.include?("leaves one")
  end

  test "#{words.inspect} is refused with #{error}: #{why}" do
    When
    select(*words)

    Then
    raised = raises(error)
    raised.message.include?(message)

    Where
    words                      | error                                                  | message                             | why
    ["cellbound-3d", "rspock"] | Dev::Cli::TargetSelector::TooManyTargetsError          | "one target at a time"              | "two positionals"
    ["opencell"]               | Dev::Lifecycle::TargetPattern::UnknownTargetError      | "names no declared target"          | "no such target"
    ["cellbound-3d-macos"]     | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError | "does not declare platform 'macos'" | "a platform the declaration lacks"
    ["rspock-win64"]           | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError | "declares no platforms"             | "a platform on a platform-less declaration"
    ["cellbound-3d-debug"]     | Dev::Lifecycle::TargetPattern::UnsupportedConfigError   | "does not declare config 'debug'"   | "a config the declaration lacks"
  end
end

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

  def select(*words)
    Dev::Cli::TargetSelector.new(declarations: all_declarations).select(parsed_args(SelectingVerb.new, words))
  end

  test "#{words.inspect} selects #{expected}" do
    Expect
    select(*words).name == expected

    Where
    words                                                    | expected
    # bare: the first declared target, its first platform and config
    []                                                       | "cellbound-3d-win64-dev"
    # a pattern fills its omitted axes with the target's defaults
    ["cellbound-3d"]                                         | "cellbound-3d-win64-dev"
    ["cellbound-3d-linux64"]                                 | "cellbound-3d-linux64-dev"
    ["cellbound-3d-release"]                                 | "cellbound-3d-win64-release"
    ["cellbound-3d-linux64-release"]                         | "cellbound-3d-linux64-release"
    ["cellbound-3d-steamworks"]                              | "cellbound-3d-steamworks-win64-release"
    ["rspock"]                                               | "rspock"
  end

  test "the selector has no flags of its own: the name is the one way to say which target" do
    Expect
    Dev::Cli::TargetSelector::FLAGS == []
    Dev::Cli::TargetSelector.new(declarations: all_declarations).declarations == all_declarations
    Dev::Cli::TargetSelector.new(declarations: all_declarations).positional.name == "target"
  end

  test "#{words.inspect} is refused with #{error}: #{why}" do
    When
    select(*words)

    Then
    raised = raises(error)
    raised.message.include?(message)

    Where
    words | error | message | why
    ["cellbound-3d", "rspock"] | Dev::Cli::TargetSelector::TooManyTargetsError          | "one target at a time"               | "two positionals"
    ["opencell"]              | Dev::Lifecycle::TargetPattern::UnknownTargetError       | "names no declared target"           | "no such target"
    ["cellbound-3d-macos"]    | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError | "does not declare platform 'macos'"  | "a platform the declaration lacks"
    ["rspock-win64"]          | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError | "declares no platforms"              | "a platform on a platform-less declaration"
    ["cellbound-3d-debug"]    | Dev::Lifecycle::TargetPattern::UnsupportedConfigError   | "does not declare config 'debug'"    | "a config the declaration lacks"
  end
end

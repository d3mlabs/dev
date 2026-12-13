# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/integration_kind"

# What an integration's pins are to dev's policies: four kinds, values.
transform!(RSpock::AST::Transformation)
class Dev::Deps::IntegrationKindTest < Minitest::Test
  KIND = Dev::Deps::IntegrationKind

  test "kinds are values: equal by kind and, under an interpreter, by which" do
    Expect
    KIND::Interpreter.new == KIND::Interpreter.new
    KIND::UnderInterpreter.new(interpreter: :ruby) == KIND::UnderInterpreter.new(interpreter: :ruby)
    KIND::UnderInterpreter.new(interpreter: :ruby) != KIND::UnderInterpreter.new(interpreter: :python)
    KIND::Image.new != KIND::Package.new
    KIND::DEFAULT == KIND::Package.new
  end
end

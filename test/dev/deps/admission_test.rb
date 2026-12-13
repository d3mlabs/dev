# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/admission"
require "dev/deps/package_id"

# Why a pin no manifest row names is in the lock: the two recorded reasons,
# as values the merge cases over.
transform!(RSpock::AST::Transformation)
class Dev::Deps::AdmissionTest < Minitest::Test
  AI_FLOW = Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow")

  test "a need and an edge are values: equal by what admitted the pin, usable as set members" do
    Expect
    Dev::Deps::Admission::ByNeed.new(integration: :xcode) == Dev::Deps::Admission::ByNeed.new(integration: :xcode)
    Dev::Deps::Admission::ByEdge.new(admitter: AI_FLOW) == Dev::Deps::Admission::ByEdge.new(admitter: AI_FLOW)
    Dev::Deps::Admission::ByNeed.new(integration: :xcode) != Dev::Deps::Admission::ByNeed.new(integration: :wwise)
    [Dev::Deps::Admission::ByNeed.new(integration: :xcode), Dev::Deps::Admission::ByNeed.new(integration: :xcode)].uniq.size == 1
  end

  test "admissions order by kind then by what admitted, so a pin's list reads the same whichever order the walk ran" do
    Given
    admissions = [
      Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :gh, name: "dev")),
      Dev::Deps::Admission::ByNeed.new(integration: :zz_tool),
      Dev::Deps::Admission::ByEdge.new(admitter: AI_FLOW),
      Dev::Deps::Admission::ByNeed.new(integration: :xcode),
    ]

    Expect
    admissions.sort == [
      Dev::Deps::Admission::ByNeed.new(integration: :xcode),
      Dev::Deps::Admission::ByNeed.new(integration: :zz_tool),
      Dev::Deps::Admission::ByEdge.new(admitter: AI_FLOW),
      Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :gh, name: "dev")),
    ]
  end
end

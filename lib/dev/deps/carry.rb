# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Dev
  module Deps
    # What a direct row acknowledges carrying out of its package's tree
    # into the consumer's own (plans#131): a fact of the row, never of the
    # package alone — a package that ships the files is not carried by a
    # repo that reaches it through another dependency. One carry exists:
    # the package's `/workflows` files, rendered to `.github/workflows/`
    # by `dev deps update` (CarriedWorkflows). A row spells it as
    # `carries: :workflows`.
    #
    # One value today: the enum is the closed set a row may name, read
    # by `deserialize` at load and listed in the refusal, and the next
    # carry a plan adds is one line here.
    class Carry < T::Enum # rubocop:disable Sorbet/MultipleTEnumValues
      enums do
        Workflows = new("workflows")
      end
    end
  end
end

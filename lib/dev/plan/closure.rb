# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # How a closed issue was closed — GitHub's state reason, the mark that
    # tells a finished node (`done`) from one the node job closed because
    # there was nothing to build (`no changes`).
    class Closure < T::Enum
      enums do
        Completed = new("completed")
        NotPlanned = new("not_planned")
      end
    end
  end
end

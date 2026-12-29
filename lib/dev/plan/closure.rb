# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # How a closed issue was closed — GitHub's state reason, the mark that
    # tells a finished node (`done`: closed as completed by a person or by
    # a pass whose agent stated the work exists, dev#1244) from one a
    # person closed as not planned (`no changes`).
    class Closure < T::Enum
      enums do
        Completed = new("completed")
        NotPlanned = new("not_planned")
      end
    end
  end
end

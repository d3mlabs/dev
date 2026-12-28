# typed: strict
# frozen_string_literal: true

require "pathname"

module Dev
  module Plan
    # The canonical plan template — the single owner of the bundled
    # tech-design document (brief sections + Tech design skeleton) and of
    # the headings `Body` and `Checks` read by name. `dev plan new`
    # scaffolds every templated plan from the bundle the installed dev
    # ships; a repo's `.github/ISSUE_TEMPLATE/` is GitHub's and dev neither
    # writes nor reads it.
    module Templates
      extend T::Sig

      # The bundled template body, relative to this file (lib/dev/plan/ →
      # repo or libexec root) — the installed location under brew, same
      # resolution as Dev::Skills::Layout::SHIPPED_SKILLS_DIR.
      BUNDLE_FILE = Pathname.new(File.expand_path(File.join(__dir__, "..", "..", "..", "share", "plan-templates", "tech-design.md")))

      # The Tech design heading a plan under a parent links the parent from.
      BACKGROUND_HEADING = "### Background"

      # The fixed subsections of `### Scope`, in template order. `dev plan
      # graph --check` and `dev plan build-node` read them by name: a body
      # carrying them is templated, one without is opaque (it builds and
      # orders by edge, but nothing can consume it by name).
      SCOPE_IN_HEADING = "#### In"
      SCOPE_OUT_HEADING = "#### Out"
      SCOPE_PROVIDES_HEADING = "#### Provides"
      SCOPE_CONSUMES_HEADING = "#### Consumes"
      SCOPE_SUBSECTIONS = T.let(
        [SCOPE_IN_HEADING, SCOPE_OUT_HEADING, SCOPE_PROVIDES_HEADING, SCOPE_CONSUMES_HEADING].freeze,
        T::Array[String],
      )

      module_function

      # @return [String] the bundled template body (markdown sections only)
      sig { returns(String) }
      def bundle_body
        BUNDLE_FILE.read
      end
    end
  end
end

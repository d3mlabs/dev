# typed: false
# frozen_string_literal: true

require "dev/plan/workspace"

# A workspace whose origin is named rather than read off the checkout's
# remote: the one fact the plan verbs need of it, for a project root
# that is a directory, not a repository.
class StandingWorkspace < Dev::Plan::Workspace
  # @param project_root [Pathname]
  # @param origin_repo [String] "owner/repo"
  def initialize(project_root:, origin_repo:)
    super(project_root: project_root)
    @origin_repo = origin_repo
  end

  def origin_repo
    @origin_repo
  end
end

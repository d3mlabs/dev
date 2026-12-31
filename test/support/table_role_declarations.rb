# typed: false
# frozen_string_literal: true

require "dev/fleet/role_declarations"
require "dev/runner_role"

# Fleet::RoleDeclarations answered from a table: the roles each
# "owner/repo@ref" declares, as the shell would read them through gh —
# the one true boundary of a reusable workflow's labels. A project not
# in the table declares none, as one keeping no `runner_roles:` does;
# every ask is recorded so a test asserts which projects were read.
class TableRoleDeclarations < Dev::Fleet::RoleDeclarations
  attr_reader :asked

  # @param roles [Hash{String => Hash{String => Array<String>}}] "owner/repo@ref" → role name → labels
  def initialize(roles = {})
    super()
    @roles = roles
    @asked = []
  end

  def at(repo:, ref:)
    @asked << "#{repo}@#{ref}"
    @roles.fetch("#{repo}@#{ref}", {}).map { |name, labels| Dev::RunnerRole::Declaration.new(name: name, labels: labels) }
  end
end

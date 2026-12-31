# typed: false
# frozen_string_literal: true

require "dev/runner_registry"

# GitHub's Actions API as a fleet deploy reads and writes it, with state
# (dev#1084): the runners at each scope — a fleet repo's management
# slots among them — an org's runner groups, each group's selected
# repositories, and the repos themselves. A stand-in for
# Dev::RunnerRegistry, the one boundary the GitHub half crosses; every
# write is recorded in order, so a test asserts what the deploy wrote
# and in which order, and a scripted refusal raises as GitHub's would.
class FakeFleetGithub < Dev::RunnerRegistry
  attr_reader :writes

  def initialize
    super(executor: nil)
    @runners = Hash.new { |hash, scope| hash[scope] = [] }
    @groups = {}
    @selections = Hash.new { |hash, key| hash[key] = [] }
    @repositories = {}
    @refusals = {}
    @writes = []
    @next_id = 100
  end

  # A runner enrolled at a scope, as GitHub lists it.
  #
  # @param scope [String] "owner/repo" or "owner"
  # @param name [String]
  # @param labels [Array<String>] its custom labels
  # @param status [String] "online" or "offline"
  # @return [FakeFleetGithub] self
  def enrolled(scope, name:, labels:, status: "online")
    @runners[scope] << Dev::RunnerRegistry::Runner.new(id: (@next_id += 1), custom_labels: labels, status: status, name: name)
    self
  end

  # A runner group at an org, selecting the repos named.
  #
  # @param org [String]
  # @param name [String]
  # @param visibility [String] "all" or "selected"
  # @param workflows [Array<String>] the pins
  # @param repos [Array<String>] the selection, for a "selected" group
  # @param allows_public [Boolean]
  # @return [FakeFleetGithub] self
  def holding_group(org, name:, visibility: "selected", workflows: [], repos: [], allows_public: false)
    group = Dev::RunnerRegistry::Group.new(
      id: (@next_id += 1), name: name, visibility: visibility, allows_public_repositories: allows_public,
      restricted_to_workflows: !workflows.empty?, selected_workflows: workflows,
    )
    @groups[[org, name]] = group
    @selections[[org, group.id]] = repos.map { |repo| Dev::RunnerRegistry::GroupRepository.new(id: repository(repo).id, full_name: repo) }
    self
  end

  # A repo made public, as its settings page would.
  def published(repo)
    @repositories[repo] = Dev::RunnerRegistry::Repository.new(id: repo.sum, full_name: repo, visibility: "public")
    self
  end

  # The next call of a method refused, as GitHub's failure would be read.
  #
  # @param method [Symbol] `:carrying`, `:group`, `:create_group!`…
  # @param error [Class] QueryError or AmendError
  # @param message [String]
  def refusing(method, error, message)
    @refusals[method] = [error, message]
    self
  end

  # The full names a group selects now, as its settings page lists them.
  def selected(org, group_name)
    @selections[[org, @groups.fetch([org, group_name]).id]].map(&:full_name)
  end

  def carrying(scope:, label:)
    refuse(:carrying)
    @runners[scope].select { |runner| runner.carries?(label) }.sort_by(&:id)
  end

  def find(scope:, name:)
    refuse(:find)
    @runners[scope].find { |runner| runner.name == name }
  end

  def group(org:, name:)
    refuse(:group)
    @groups[[org, name]]
  end

  def create_group!(org:, name:, visibility:, allows_public_repositories:, selected_workflows:)
    refuse(:create_group!)
    @writes << [:create_group, org, name, visibility, selected_workflows]
    @groups[[org, name]] = Dev::RunnerRegistry::Group.new(
      id: (@next_id += 1), name: name, visibility: visibility, allows_public_repositories: allows_public_repositories,
      restricted_to_workflows: !selected_workflows.empty?, selected_workflows: selected_workflows,
    )
  end

  def update_group!(org:, group_id:, selected_workflows:, visibility: nil, allows_public_repositories: nil)
    refuse(:update_group!)
    @writes << [:update_group, org, group_id, visibility, allows_public_repositories, selected_workflows]
    key, before = @groups.find { |(at, _name), candidate| at == org && candidate.id == group_id }
    # GitHub clears the selection when a PATCH names the visibility.
    @selections[[org, group_id]] = [] if visibility
    @groups[key] = Dev::RunnerRegistry::Group.new(
      id: group_id, name: before.name, visibility: visibility || before.visibility,
      allows_public_repositories: allows_public_repositories.nil? ? before.allows_public_repositories : allows_public_repositories,
      restricted_to_workflows: !selected_workflows.empty?, selected_workflows: selected_workflows,
    )
  end

  def group_repositories(org:, group_id:)
    refuse(:group_repositories)
    @selections[[org, group_id]]
  end

  def select_group_repositories!(org:, group_id:, repository_ids:)
    refuse(:select_group_repositories!)
    @writes << [:select, org, group_id, repository_ids]
    @selections[[org, group_id]] = repository_ids.map do |id|
      repository = @repositories.values.find { |candidate| candidate.id == id }
      Dev::RunnerRegistry::GroupRepository.new(id: id, full_name: repository.full_name)
    end
  end

  def repository(repo)
    @repositories[repo] ||= Dev::RunnerRegistry::Repository.new(id: repo.sum, full_name: repo, visibility: "private")
  end

  private

  def refuse(method)
    error, message = @refusals.delete(method)
    raise error, message if error
  end
end

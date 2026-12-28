# typed: strict
# frozen_string_literal: true

require "set"
require_relative "value_equality"

module Dev
  # Who may land a job on a runner: from which repos, through which
  # workflows, on which labels. The scope decides who fixes the repos —
  # the repo itself, or a runner group's selection — and only a group can
  # pin the workflows, so reach is a property of the role
  # (RunnerRole#expected_reach).
  class Reach
    extend T::Sig
    include Dev::ValueEquality::Derived

    # Every repository in the org (a group with visibility "all").
    ALL = :all
    # Any workflow at all (no pin — the repo's own workflows, or an
    # unrestricted group).
    ANY = :any
    # Whatever the runner group pins: its owner's to fix (the fleet's
    # plan), so an expectation holding nothing against it — a role in a
    # group whose contract at hand carries no pins.
    GROUPS = :groups

    # The repo a registration is for, whether it is public, and whether
    # the registration is made at the repo's org — where a runner group
    # fixes the reach — rather than at the repo itself.
    class Target < T::Struct
      const :repo, String
      const :public, T::Boolean
      const :org_scoped, T::Boolean
    end

    # A runner that any workflow of a public repo could use: an approved
    # fork PR's YAML could land on it. Raised by the role instead of a
    # reach.
    class ExposedError < RuntimeError; end

    sig { returns(T.any(Symbol, T::Set[String])) }
    attr_reader :repos

    sig { returns(T.any(Symbol, T::Set[String])) }
    attr_reader :workflows

    sig { returns(T::Set[String]) }
    attr_reader :labels

    # @param repos [Symbol, Set<String>] ALL, or the repos that may send jobs
    # @param workflows [Symbol, Set<String>] ANY, GROUPS (an expectation only), or the pinned workflows
    # @param labels [Set<String>] the labels a job must ask for
    sig { params(repos: T.any(Symbol, T::Set[String]), workflows: T.any(Symbol, T::Set[String]), labels: T::Set[String]).void }
    def initialize(repos:, workflows:, labels:)
      @repos = repos
      @workflows = workflows
      @labels = labels
    end

    # Whether only named workflows may use the runner.
    sig { returns(T::Boolean) }
    def pinned?
      @workflows.is_a?(Set)
    end

    # Whether the workflows clause is the group owner's to fix rather
    # than this reach's: nothing to hold an observed pin against.
    sig { returns(T::Boolean) }
    def defers_workflows?
      @workflows == GROUPS
    end

    # Whether every repo in the org may send jobs.
    sig { returns(T::Boolean) }
    def open?
      @repos == ALL
    end

    # Whether a repo's jobs may target the runner: every repo's when
    # open, else one of the selection — compared the way GitHub names
    # repos, case-insensitively.
    #
    # @param repo [String] "owner/repo"
    # @return [Boolean]
    sig { params(repo: String).returns(T::Boolean) }
    def admits?(repo)
      repos = @repos
      return true if repos == ALL

      T.cast(repos, T::Set[String]).any? { |name| name.casecmp?(repo) }
    end

    # @return [Array] the members that constitute identity
    sig { override.returns(T::Array[T.anything]) }
    def equality_members
      [@repos, @workflows, @labels]
    end
  end
end

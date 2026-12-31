# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require "dev/value_equality"
require_relative "role_declarations"

module Dev
  module Fleet
    # What a repo's workflows ask of self-hosted runners (dev#1085): per
    # job whose `runs-on` names `self-hosted`, the labels it demands —
    # the `runs-on` string, list or `labels:` of its group form — and,
    # per job calling another repo's reusable workflow (`uses:
    # owner/repo/path@ref`), the labels of each role that project
    # declares at the ref (RoleDeclarations), as the reusable workflow's
    # own `runs-on` is an expression over its caller's inputs and spells
    # none. A job on GitHub's runners (no `self-hosted`) asks the fleet
    # nothing; a local reusable workflow (`uses: ./…`) is scanned as a
    # file of its own.
    #
    # The labels GitHub gives every self-hosted runner (IMPLICIT_LABELS)
    # are not a demand; a label that is an expression (`${{ … }}`) is
    # decided at run time, and the demand carrying one says so
    # (Demand#dynamic?) so a lint reports it rather than judging it.
    class WorkflowDemands
      extend T::Sig

      # A workflow file that is not YAML, not a mapping, or whose `jobs:`
      # or a job's `runs-on` is not in GitHub's grammar.
      class MalformedWorkflowError < RuntimeError; end

      WORKFLOWS_DIR = ".github/workflows"
      WORKFLOW_GLOBS = T.let(["*.yml", "*.yaml"].freeze, T::Array[String])
      JOBS_KEY = "jobs"
      RUNS_ON_KEY = "runs-on"
      USES_KEY = "uses"
      GROUP_LABELS_KEY = "labels"
      SELF_HOSTED = "self-hosted"
      # The labels GitHub puts on every self-hosted runner by what it is:
      # a demand for one is met by any slot.
      IMPLICIT_LABELS = T.let([SELF_HOSTED, "linux", "macos", "windows", "x64", "x86", "arm", "arm64"].freeze, T::Array[String])
      EXPRESSION = /\$\{\{/
      # `uses: owner/repo/path@ref`, another repo's reusable workflow; a
      # local one starts with `./`.
      REMOTE_USES = %r{\A(?<owner>[^/@\s]+)/(?<repo>[^/@\s]+)/(?<path>[^@\s]+)@(?<ref>\S+)\z}

      # One job's ask: the workflow it is in, the job, the labels, and —
      # for a job calling a reusable workflow — what the labels were read
      # from.
      class Demand < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        # The workflow file, relative to the repo root.
        const :workflow, Pathname
        const :job, String
        # As written, implicit labels and duplicates removed.
        const :labels, T::Array[String]
        # "<uses>, role <name>" for a reusable workflow's; nil for a job's own `runs-on`.
        const :via, T.nilable(String)

        # Whether a label is decided at run time, so nothing can be
        # checked of it here.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def dynamic?
          labels.any? { |label| label.match?(EXPRESSION) }
        end

        # @return [String] "<workflow>: job <job>[ (<via>)]", as a lint's line names the demand
        sig { returns(String) }
        def to_s
          "#{workflow}: job #{job}#{" (#{via})" if via}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [workflow, job, labels, via]
        end
      end

      # @param root [Pathname] the repo's checkout
      # @param roles [RoleDeclarations] where a reusable workflow's roles are read
      sig { params(root: Pathname, roles: RoleDeclarations).void }
      def initialize(root:, roles:)
        @root = root
        @roles = roles
      end

      # Every demand of the repo's workflows, in file then job order.
      #
      # @return [Array<Demand>]
      # @raise [MalformedWorkflowError]
      # @raise [RoleDeclarations::ReadError]
      sig { returns(T::Array[Demand]) }
      def read
        workflow_files.flat_map { |path| demands_of(path) }
      end

      private

      # @return [Array<Pathname>] every workflow file, sorted
      sig { returns(T::Array[Pathname]) }
      def workflow_files
        dir = @root / WORKFLOWS_DIR
        WORKFLOW_GLOBS.flat_map { |glob| Pathname.glob(dir / glob) }.sort
      end

      # @param path [Pathname] a workflow file
      # @return [Array<Demand>]
      # @raise [MalformedWorkflowError]
      # @raise [RoleDeclarations::ReadError]
      sig { params(path: Pathname).returns(T::Array[Demand]) }
      def demands_of(path)
        workflow = path.relative_path_from(@root)
        document = YAML.safe_load(path.read, permitted_classes: [Symbol], aliases: true)
        raise MalformedWorkflowError, "#{workflow}: expected a mapping" unless document.is_a?(Hash)

        jobs = document[JOBS_KEY]
        return [] if jobs.nil?
        raise MalformedWorkflowError, "#{workflow}: `#{JOBS_KEY}:` is not a mapping" unless jobs.is_a?(Hash)

        jobs.flat_map do |name, job|
          raise MalformedWorkflowError, "#{workflow}: job #{name} is not a mapping" unless job.is_a?(Hash)

          demands_of_job(workflow, name.to_s, job)
        end
      rescue Psych::SyntaxError => e
        raise MalformedWorkflowError, "#{workflow}: #{e.message}"
      end

      # @param workflow [Pathname] the file, relative
      # @param name [String] the job's key
      # @param job [Hash] the job's mapping
      # @return [Array<Demand>] none for a job on GitHub's runners or calling a local workflow
      # @raise [MalformedWorkflowError]
      # @raise [RoleDeclarations::ReadError]
      sig { params(workflow: Pathname, name: String, job: T::Hash[T.untyped, T.untyped]).returns(T::Array[Demand]) }
      def demands_of_job(workflow, name, job)
        uses = job[USES_KEY]
        return reusable_demands(workflow, name, uses.to_s) if uses

        labels = labels_of(workflow, name, job[RUNS_ON_KEY])
        return [] unless labels.any? { |label| label.casecmp?(SELF_HOSTED) }

        [Demand.new(workflow: workflow, job: name, labels: demanded(labels), via: nil)]
      end

      # The demands of a job calling a reusable workflow: one per role
      # the called project declares at the ref.
      #
      # @param workflow [Pathname]
      # @param name [String] the job's key
      # @param uses [String] the `uses:` as written
      # @return [Array<Demand>]
      # @raise [RoleDeclarations::ReadError]
      sig { params(workflow: Pathname, name: String, uses: String).returns(T::Array[Demand]) }
      def reusable_demands(workflow, name, uses)
        match = REMOTE_USES.match(uses)
        return [] if match.nil?

        @roles.at(repo: "#{match[:owner]}/#{match[:repo]}", ref: T.must(match[:ref])).map do |role|
          Demand.new(workflow: workflow, job: name, labels: demanded(role.labels), via: "#{uses}, role #{role.name}")
        end
      end

      # A `runs-on` as GitHub reads it: a label, a list of labels, or a
      # group form whose `labels:` is either.
      #
      # @param workflow [Pathname]
      # @param name [String] the job's key
      # @param value [Object] the `runs-on` as YAML delivered it
      # @return [Array<String>] as written; empty for a job naming none
      # @raise [MalformedWorkflowError]
      sig { params(workflow: Pathname, name: String, value: T.untyped).returns(T::Array[String]) }
      def labels_of(workflow, name, value)
        written = value.is_a?(Hash) ? value[GROUP_LABELS_KEY] : value
        case written
        when nil then []
        when String then [written]
        when Array then written.map(&:to_s)
        else raise MalformedWorkflowError, "#{workflow}: job #{name}'s `#{RUNS_ON_KEY}:` is #{value.inspect}, not a label, a list or a group form"
        end
      end

      # @param labels [Array<String>] as written
      # @return [Array<String>] without GitHub's implicit labels or repeats, order kept
      sig { params(labels: T::Array[String]).returns(T::Array[String]) }
      def demanded(labels)
        labels.reject { |label| IMPLICIT_LABELS.any? { |implicit| implicit.casecmp?(label) } }.uniq { |label| label.downcase }
      end
    end
  end
end

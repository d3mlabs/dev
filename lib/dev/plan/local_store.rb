# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "body"
require_relative "content"
require_relative "issue_ref"
require_relative "node"
require_relative "node_facts"
require_relative "plan"
require_relative "store"
require_relative "workspace"

module Dev
  module Plan
    # The Store over a directory of pulled plan files (plans#137, *the
    # pulled plan file is the one local shape*): each file's header
    # carries the facts `dev plan pull` read of its issue under `store:`,
    # its body the issue's text. `fetch(ref)` is the plan whose root is
    # the file linked to the ref and whose nodes are the files its
    # `sub_issues` name; `fetch_leaf` the root alone; `open_plans` the
    # repo's open files that are no one's sub-issue. A ref without a file,
    # or with a file nothing has pulled since `store:` was added, cannot
    # be read — the reader records it as GitHub's refusal of a private
    # issue. The directory is read on every call: a driver refreshes the
    # files between passes, and the store answers what is on disk now.
    class LocalStore < Store
      extend T::Sig

      # A pulled plan file as the store reads it: the issue it is linked
      # to, its facts and its body.
      class PlanFile
        extend T::Sig

        sig { returns(Pathname) }
        attr_reader :path

        sig { returns(IssueRef) }
        attr_reader :ref

        sig { returns(NodeFacts) }
        attr_reader :facts

        sig { returns(Body) }
        attr_reader :body

        # @param path [Pathname]
        # @param ref [IssueRef] the header's `issue:`
        # @param facts [NodeFacts] the header's `store:`
        # @param body [Body] the file's markdown body, parsed
        sig { params(path: Pathname, ref: IssueRef, facts: NodeFacts, body: Body).void }
        def initialize(path:, ref:, facts:, body:)
          @path = path
          @ref = ref
          @facts = facts
          @body = body
        end

        # @return [Node] the issue as the facts and the body make it
        sig { returns(Node) }
        def node
          facts.node(ref: ref, body: body)
        end
      end

      # @param directory [Pathname] where the pulled plan files are (`.cursor/plans/`)
      sig { params(directory: Pathname).void }
      def initialize(directory:)
        super()
        @directory = directory
      end

      sig { override.params(ref: IssueRef).returns(Plan) }
      def fetch(ref)
        files = plan_files
        root = file_of(files, ref)
        Plan.new(root: root.node, nodes: root.facts.sub_issues.map { |child| file_of(files, child).node })
      end

      sig { override.params(ref: IssueRef).returns(Node) }
      def fetch_leaf(ref)
        file_of(plan_files, ref).node
      end

      # The files whose `blocked_by` names the ref: the directory is the
      # whole graph the store knows, so the inverse edge is read off it.
      sig { override.params(ref: IssueRef).returns(T::Array[IssueRef]) }
      def blocking(ref)
        files = plan_files
        file_of(files, ref)
        files.values.select { |file| file.facts.blocked_by.include?(ref) }.map(&:ref)
      end

      sig { override.params(owner_repo: String).returns(T::Array[IssueRef]) }
      def open_plans(owner_repo)
        plan_files.values.select { |file| file.ref.owner_repo == owner_repo && file.facts.parent.nil? && file.facts.closure.nil? }
          .map(&:ref)
      end

      private

      # @param files [Hash{IssueRef => PlanFile}] the directory as read
      # @param ref [IssueRef]
      # @return [PlanFile]
      # @raise [Store::UnreadableError] no file is linked to the ref, or its header carries no facts
      sig { params(files: T::Hash[IssueRef, PlanFile], ref: IssueRef).returns(PlanFile) }
      def file_of(files, ref)
        files.fetch(ref) do
          unpulled = linked_files.find { |_path, content| T.must(content.header).issue_ref == ref.to_s }
          if unpulled
            raise Store::UnreadableError,
              "#{unpulled.fetch(0)} carries no readable `store:` block — `dev plan pull #{ref}` writes it"
          end

          raise Store::UnreadableError, "#{ref} has no plan file under #{@directory}"
        end
      end

      # Every linked file carrying facts, by the issue it is linked to.
      # Two files linked to one issue cannot both be the issue's: the
      # later in name order stands, as `Workspace#linked_plan_files`
      # orders them.
      #
      # @return [Hash{IssueRef => PlanFile}]
      sig { returns(T::Hash[IssueRef, PlanFile]) }
      def plan_files
        linked_files.each_with_object({}) do |(path, content), files|
          header = T.must(content.header)
          facts = header.store
          next if facts.nil?

          ref = IssueRef.new(owner_repo: header.owner_repo, number: header.number)
          files[ref] = PlanFile.new(path: path, ref: ref, facts: facts, body: Body.parse(content.body, owner_repo: ref.owner_repo))
        end
      end

      # Every plan file of the directory carrying a header, parsed through
      # `Content` — the one parser of the file.
      #
      # @return [Array<Array(Pathname, Content)>] in name order
      sig { returns(T::Array[[Pathname, Content]]) }
      def linked_files
        return [] unless @directory.directory?

        @directory.glob(Workspace::PLAN_GLOB).sort.filter_map do |path|
          content = Content.parse(path.read)
          [path, content] unless content.header.nil?
        end
      end
    end
  end
end

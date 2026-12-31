# typed: strict
# frozen_string_literal: true

require "json"
require_relative "check"
require_relative "derivation"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "node"
require_relative "reach"
require_relative "requester"
require_relative "run"
require_relative "state"
require_relative "topology"

module Dev
  module Plan
    # The graph as a surface reads it (plans#104, *dev emits the model*):
    # the shown nodes in topological order with their derived state,
    # depth, edges and links, the ready set, the critical path and the
    # check findings. `--json` prints `to_h`; the terminal renders the
    # same rows. Versioned by `schema`: a surface refuses a schema it does
    # not know rather than guessing. Each row carries its state's `glyph`
    # beside `state`, so a surface prints it and keeps no table of its own.
    class Snapshot
      extend T::Sig

      # The snapshot's JSON shape; bumped when a field changes meaning — an
      # added key (`glyph`, dev#1146) is compatible with every reader.
      SCHEMA = "dev-plan-graph/1"

      # One shown node with what the snapshot says about it.
      class Row
        extend T::Sig

        sig { returns(Node) }
        attr_reader :node

        sig { returns(Derivation::Derived) }
        attr_reader :derived

        sig { returns(Integer) }
        attr_reader :depth

        # @return [Run, nil] the node's latest run, when the executor knows one
        sig { returns(T.nilable(Run)) }
        attr_reader :run

        # @return [Boolean] whether the node lies outside the ref's subtree
        sig { returns(T::Boolean) }
        attr_reader :external

        # @return [DriverIdentity, nil] who drives the node — the driving
        #   assignee on it or its nearest ancestor (dev#1295), nil when none
        sig { returns(T.nilable(DriverIdentity)) }
        attr_reader :driver

        # @return [Requester, nil] who a pass of the node would be for —
        #   its human assignees, else its plan's, else its driver
        #   (dev#1298) — nil when nothing names one
        sig { returns(T.nilable(Requester)) }
        attr_reader :requester

        sig do
          params(
            node: Node, derived: Derivation::Derived, depth: Integer, run: T.nilable(Run), external: T::Boolean, driver: T.nilable(DriverIdentity),
            requester: T.nilable(Requester),
          ).void
        end
        def initialize(node:, derived:, depth:, run:, external:, driver:, requester:)
          @node = node
          @derived = derived
          @depth = depth
          @run = run
          @external = external
          @driver = driver
          @requester = requester
        end

        sig { returns(State) }
        def state
          derived.state
        end

        # @return [Hash] the row as the JSON carries it
        sig { returns(T::Hash[String, T.untyped]) }
        def to_h
          {
            "ref" => node.ref.to_s,
            "title" => node.title,
            "repo" => node.repo,
            "plan" => node.parent&.to_s,
            "state" => state.serialize,
            "glyph" => state.glyph,
            "reason" => derived.reason,
            "depth" => depth,
            "manual" => node.manual?,
            "templated" => node.templated?,
            "sub_plan" => node.plan?,
            "external" => external,
            "blocked_by" => node.blocked_by.map(&:to_s),
            "pr" => node.pull_request&.url,
            "run" => run&.url,
            "assignees" => node.assignees,
            "driver" => driver&.login,
            "requester" => requester&.logins,
          }
        end
      end

      sig { returns(Reach) }
      attr_reader :reach

      # @return [Array<Row>] the shown nodes, by depth then title
      sig { returns(T::Array[Row]) }
      attr_reader :rows

      sig { returns(T::Array[Check]) }
      attr_reader :checks

      # @return [Array<IssueRef>] the longest blocker chain among the rows
      sig { returns(T::Array[IssueRef]) }
      attr_reader :critical_path

      # @param reach [Reach]
      # @param derived [Hash{IssueRef => Derivation::Derived}] every node's state
      # @param checks [Array<Check>]
      # @param runs [Hash{IssueRef => Run}] the runs the executor knows
      sig do
        params(
          reach: Reach,
          derived: T::Hash[IssueRef, Derivation::Derived],
          checks: T::Array[Check],
          runs: T::Hash[IssueRef, Run],
        ).void
      end
      def initialize(reach:, derived:, checks:, runs: {})
        @reach = reach
        @checks = checks
        shown = reach.shown.map { |ref| reach.node(ref) }
        topology = Topology.new(nodes: shown, edges: reach.edges)
        @rows = T.let(
          topology.order.map do |ref|
            Row.new(
              node: reach.node(ref), derived: derived.fetch(ref), depth: topology.depth(ref), run: runs[ref],
              external: reach.external?(ref), driver: reach.driver_of(ref), requester: reach.requester_of(ref),
            )
          end,
          T::Array[Row],
        )
        @critical_path = T.let(topology.critical_path, T::Array[IssueRef])
      end

      # @return [Array<Row>] the rows a driver would dispatch now
      sig { returns(T::Array[Row]) }
      def ready
        rows.select { |row| row.state.startable? }
      end

      # @return [Boolean] whether any check failed
      sig { returns(T::Boolean) }
      def failed?
        checks.any?(&:failure?)
      end

      # @return [Hash] the snapshot, JSON-ready
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        {
          "schema" => SCHEMA,
          "plan" => reach.scope,
          "nodes" => rows.map(&:to_h),
          "ready" => ready.map { |row| row.node.ref.to_s },
          "critical_path" => critical_path.map(&:to_s),
          "checks" => checks.map { |check| { "level" => check.level.serialize, "ref" => check.ref&.to_s, "message" => check.message } },
        }
      end

      # @return [String] `to_h` as pretty JSON, newline-terminated
      sig { returns(String) }
      def json
        "#{JSON.pretty_generate(to_h)}\n"
      end
    end
  end
end

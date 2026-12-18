# typed: strict
# frozen_string_literal: true

require "dev/enrolled_runner"
require "dev/value_equality"

module Dev
  class RunnerFamily
    # The one token that names a family — this host's slots of one role
    # at one scope, in one runner group — and, with an ordinal, one slot
    # of it: `<scope>[:<group>]:<role>[:<n>]`. Each `:` narrows one
    # level, and the scope's shape decides the kinds: a scope with `/` is
    # a repo and the next segment is the role (a repo registration joins
    # no group); a scope without is an org, the next segment is the group
    # (an org runner is always in one — `Default` at minimum), then the
    # role. A trailing integer is one slot, the runner's ordinal (slot 1
    # unsuffixed in names and dirs, `n` ≥ 2 carrying `-<n>`).
    #
    #   d3mlabs:ai-flow:agent                  the org's agent pool on this host
    #   d3mlabs:ue-hosted:build-host           a human pool (register --org --labels … --group ue-hosted)
    #   JPDuchesne/snappy:agent                snappy's agent lane
    #   d3mlabs/cellbound-3d:build-host        a repo's build host
    #   d3mlabs:ai-flow:agent:2                one slot
    #
    # Every prefix is a selector for the set below it (#covers?):
    # `d3mlabs` every family at the org, `d3mlabs:ai-flow` every family in
    # the group — and the group itself, for `grant`. `dev runner status`
    # titles each frame with the family's id, and `status`, `unregister`
    # and `grant` take one back, so what is read off the screen is what
    # is typed. The id names where the slots *are* — the group GitHub has
    # them in — never where a declaration says they should be.
    #
    # Distinct from RunnerRole::Address (`owner/repo:name[@ref]`), which
    # names a declaration and appears only after `--role`: a repo-scoped
    # family id and an address share the shape `owner/repo:name`, never a
    # position. Parsed and spelled here alone.
    class Id
      extend T::Sig
      include Dev::ValueEquality::Derived

      # Not `<scope>[:<group>]:<role>[:<n>]`.
      class MalformedIdError < ArgumentError; end

      SEPARATOR = ":"
      # A slot's ordinal as spelled: digits, 1 or more (checked as a number).
      ORDINAL = /\A\d+\z/
      EXAMPLE = "d3mlabs:ai-flow:agent"
      SHAPE = "<owner>:<group>:<role>[:<n>] at an org, <owner/repo>:<role>[:<n>] at a repo"

      # The scope the slots are registered at: "owner" or "owner/repo".
      sig { returns(String) }
      attr_reader :scope

      # The runner group an org family's slots sit in; nil for a repo
      # scope (no group there) and for an org prefix naming none.
      sig { returns(T.nilable(String)) }
      attr_reader :group

      # The role's name; nil for a prefix above the family.
      sig { returns(T.nilable(String)) }
      attr_reader :role

      # The slot's ordinal; nil for a family or a prefix.
      sig { returns(T.nilable(Integer)) }
      attr_reader :slot

      # @param scope [String] "owner" or "owner/repo"
      # @param group [String, nil] the runner group, at an org
      # @param role [String, nil] the role's name
      # @param slot [Integer, nil] the slot's ordinal, ≥ 1
      # @raise [MalformedIdError] a segment that cannot be, or one named below a missing one
      sig { params(scope: String, group: T.nilable(String), role: T.nilable(String), slot: T.nilable(Integer)).void }
      def initialize(scope:, group: nil, role: nil, slot: nil)
        self.class.check_segment!("scope", scope)
        self.class.check_segment!("group", group) if group
        self.class.check_segment!("role", role) if role
        self.class.check_repo!(scope) if scope.include?("/")
        raise MalformedIdError, "a repo-scoped id (#{scope}) names no group — a repo registration joins none" if group && scope.include?("/")
        raise MalformedIdError, "an org-scoped family id names its group before the role (#{scope}:<group>:#{role})" if role && !group && !scope.include?("/")
        raise MalformedIdError, "a slot ordinal names a slot of a family — role missing in #{scope}#{SEPARATOR}#{slot}" if slot && role.nil?
        raise MalformedIdError, "a slot ordinal is 1 or more, not #{slot}" if slot && slot < 1

        @scope = scope
        @group = group
        @role = role
        @slot = slot
      end

      class << self
        extend T::Sig

        # @param text [String] `<scope>[:<group>]:<role>[:<n>]`, or a prefix of one
        # @return [Id]
        # @raise [MalformedIdError]
        sig { params(text: String).returns(Id) }
        def parse(text)
          segments = text.split(SEPARATOR, -1)
          scope = segments.shift
          if scope.nil? || scope.empty? || segments.any?(&:empty?)
            raise MalformedIdError, "#{text.inspect} is not a family id — #{SHAPE} (#{EXAMPLE})"
          end

          group = scope.include?("/") ? nil : segments.shift
          role = segments.shift
          ordinal = segments.shift
          unless segments.empty?
            raise MalformedIdError, "#{text.inspect} is not a family id — #{SHAPE} (#{EXAMPLE}); #{segments.join(SEPARATOR).inspect} is one level too many"
          end

          if ordinal && !ordinal.match?(ORDINAL)
            raise MalformedIdError, "#{text.inspect} is not a family id — the segment after the role is the slot's ordinal, not #{ordinal.inspect}"
          end

          new(scope: scope, group: group, role: role, slot: ordinal && Integer(ordinal, 10))
        end

        # A segment holds no separator and is not empty.
        #
        # @param what [String] the segment's name, for the message
        # @param value [String]
        # @raise [MalformedIdError]
        sig { params(what: String, value: String).void }
        def check_segment!(what, value)
          return unless value.empty? || value.include?(SEPARATOR) || value.match?(/\s/)

          raise MalformedIdError, "#{value.inspect} cannot be a family id's #{what} (empty, or holding `#{SEPARATOR}` or whitespace)"
        end

        # A repo scope is an owner and a name — the one owner/repo check
        # dev has (EnrolledRunner); the runner it derives is not wanted,
        # the refusal is.
        #
        # @param scope [String]
        # @raise [MalformedIdError]
        sig { params(scope: String).void }
        def check_repo!(scope)
          EnrolledRunner.for(scope)
        rescue EnrolledRunner::MalformedRepoError => e
          raise MalformedIdError, "#{scope.inspect} is not a family id's scope — #{e.message}"
        end
      end

      # Whether the scope is an org (its slots in a runner group) rather
      # than a repo.
      sig { returns(T::Boolean) }
      def org_scoped?
        !@scope.include?("/")
      end

      # The org the scope belongs to: the scope itself, or the repo's owner.
      sig { returns(String) }
      def org
        T.must(@scope.split("/").first)
      end

      # Whether the id names a family — a role, no slot.
      sig { returns(T::Boolean) }
      def family?
        !@role.nil? && @slot.nil?
      end

      # Whether the id names one slot.
      sig { returns(T::Boolean) }
      def slot?
        !@slot.nil?
      end

      # Whether the id is an org group's prefix — `d3mlabs:ai-flow` —
      # every family in the group, and the group itself.
      sig { returns(T::Boolean) }
      def group_prefix?
        org_scoped? && !@group.nil? && @role.nil?
      end

      # Whether the id is a scope alone — every family there.
      sig { returns(T::Boolean) }
      def scope_prefix?
        @group.nil? && @role.nil?
      end

      # The family the id names or is a slot of; self for a family.
      #
      # @return [Id]
      # @raise [MalformedIdError] for a prefix above the family
      sig { returns(Id) }
      def family
        raise MalformedIdError, "#{self} names no family — a family id ends in its role (#{EXAMPLE})" if @role.nil?
        return self if @slot.nil?

        Id.new(scope: @scope, group: @group, role: @role)
      end

      # The group's prefix an org id is under — `d3mlabs:ai-flow` for
      # `d3mlabs:ai-flow:agent:2`; self for one — nil for a repo scope or
      # an org alone.
      #
      # @return [Id, nil]
      sig { returns(T.nilable(Id)) }
      def group_prefix
        return nil if @group.nil?

        Id.new(scope: @scope, group: @group)
      end

      # The scope's prefix: every family at the scope.
      #
      # @return [Id]
      sig { returns(Id) }
      def scope_prefix
        Id.new(scope: @scope)
      end

      # The family's slot `n`.
      #
      # @param ordinal [Integer] ≥ 1
      # @return [Id]
      # @raise [MalformedIdError] for a prefix above the family
      sig { params(ordinal: Integer).returns(Id) }
      def at_slot(ordinal)
        Id.new(scope: @scope, group: @group, role: family.role, slot: ordinal)
      end

      # Every prefix of the id, widest first, the id itself last: the
      # scope, the group (at an org), the family, the slot — what Tab
      # completes from one enrollment.
      #
      # @return [Array<Id>]
      sig { returns(T::Array[Id]) }
      def prefixes
        [scope_prefix, group_prefix, (family if @role), (self if @slot)].compact.uniq
      end

      # Whether this id, read as a selector, names `other` or a set it
      # belongs to: every segment this id spells, `other` spells the
      # same. The scope compares as GitHub does, case-blind.
      #
      # @param other [Id]
      # @return [Boolean]
      sig { params(other: Id).returns(T::Boolean) }
      def covers?(other)
        return false unless @scope.casecmp?(other.scope)
        return false if @group && @group != other.group
        return false if @role && @role != other.role
        return false if @slot && @slot != other.slot

        true
      end

      # What the id names, for a sentence: "org", "repo", "group",
      # "family" or "slot".
      sig { returns(String) }
      def kind
        return "slot" if slot?
        return "family" if family?
        return "group" if group_prefix?

        org_scoped? ? "org" : "repo"
      end

      # @return [String] `<scope>[:<group>]:<role>[:<n>]`
      sig { returns(String) }
      def to_s
        [@scope, @group, @role, @slot].compact.join(SEPARATOR)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@scope, @group, @role, @slot]
      end
    end
  end
end

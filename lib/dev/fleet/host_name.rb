# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Fleet
    # The name a fleet knows a host by: the key the pools file's `hosts:`
    # block spells, what `dev runner join --as <name>` records on the
    # host, and the name `plan`, `apply` and `status` find the host's
    # share of a plan under — never the machine's hostname, which the
    # fleet does not read (dev#1208). The name is also a runner label:
    # the management slot advertises `host-<name>` (#label), which is how
    # the fleet repo's runners say which host each management slot is,
    # so the grammar is GitHub's label grammar — letters, digits, `-`,
    # `_` and `.`, nothing else, and not empty.
    class HostName
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A name that is not a GitHub label.
      class NotALabelError < ArgumentError; end

      # GitHub's runner label grammar, as config.sh and the API accept a
      # custom label.
      PATTERN = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

      # What the management slot's second label starts with.
      LABEL_PREFIX = "host-"

      # @param text [String] the name as typed or read
      # @raise [NotALabelError]
      sig { params(text: String).void }
      def initialize(text)
        unless text.match?(PATTERN)
          raise NotALabelError,
            "#{text.inspect} cannot be a host's name — a fleet's host name is a GitHub label: letters, digits, `-`, `_` and `.`"
        end

        @text = text
      end

      # The label the host's management slot advertises: `host-<name>`.
      #
      # @return [String]
      sig { returns(String) }
      def label
        "#{LABEL_PREFIX}#{@text}"
      end

      # @return [String] the name
      sig { returns(String) }
      def to_s
        @text
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@text]
      end
    end
  end
end

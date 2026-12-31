# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Lifecycle
    # One flag a publisher adds to `deploy <channel>`: a way to set one of
    # its options from the command line — the option dev.yml would set
    # under the channel's own name (Channel#options), given for this one
    # deploy. The flag takes a value, always: a publisher's option is a
    # word of its vocabulary, and the verb hands the value over as typed,
    # for the publisher to read as it reads dev.yml's. The verb renders
    # the flag, forwards it across a dispatch and merges the value into
    # the channel's options; it never reads the value itself.
    class PublisherFlag < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [String] the flag as typed, `--wait`
      const :name, String
      # @return [String] the option the value sets, `wait`
      const :option, String
      # @return [String] what the flag does, for the usage listing
      const :desc, String

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [name, option, desc]
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../platform"
require_relative "../value_equality"
require_relative "manifest_error"

module Dev
  module Deps
    # An environment of dependencies.rb: a base plus the rows installed into
    # it. Two kinds, each a block of the manifest — `image "name", from: do
    # … end`, the image by name, and `host :darwin do … end`, the host of
    # one OS. A row inside a block exists in that environment; a row outside
    # every block is universal (no Environment at all). The lock records
    # which environments hold each pin (Dependency#environments), and an
    # install asks whether the environment it runs in is one of them.
    #
    # Sealed: a third kind is unrepresentable.
    module Environment
      extend T::Sig
      extend T::Helpers

      # Every includer is an Object; this tells Sorbet the Object protocol
      # exists on a value typed as the interface.
      include Kernel

      abstract!
      sealed!

      # A `host` block naming an OS dev never runs on as a host.
      class UnknownHostError < ManifestError; end

      # The lock's key for the set of environments holding a pin.
      METADATA_KEY = "environments"

      # The lock's keys under METADATA_KEY, one per kind.
      HOST_KEY = "host"
      IMAGE_KEY = "image"

      class << self
        extend T::Sig

        # The environment this machine is: the image it was provisioned
        # from — a container of the image, or a host baked from it, each
        # carrying the image's marker (Dev::HostEnvironment#name) — else
        # the host of its OS. The one resolution an install filters the
        # lock by and `dev deps path` answers from.
        #
        # @param image [String, nil] the marker's image name; nil on a bare machine
        # @param host_os [String] this machine's OS (Deps.detect_host — "darwin" / "linux")
        # @return [Environment]
        # @raise [UnknownHostError] for an OS dev never hosts on
        sig { params(image: T.nilable(String), host_os: String).returns(Environment) }
        def current(image:, host_os:)
          return Image.new(name: image) if image

          Host.new(os: host_os.to_sym)
        end

        # The lock's spelling of a set of environments: the host OSes and
        # the image names, each sorted, each key only when non-empty.
        #
        # @param environments [Enumerable<Environment>]
        # @return [Hash{String => Array<String>}]
        sig { params(environments: T::Enumerable[Environment]).returns(T::Hash[String, T::Array[String]]) }
        def serialize(environments)
          hosts = environments.grep(Host).map { |host| host.os.to_s }.sort
          images = environments.grep(Image).map(&:name).sort
          serialized = {}
          serialized[HOST_KEY] = hosts unless hosts.empty?
          serialized[IMAGE_KEY] = images unless images.empty?
          serialized
        end

        # The set a lock entry's `environments` block names; nil when the
        # entry has none (a universal pin, and every pin of a lock written
        # before placement was recorded).
        #
        # @param metadata [Hash{String => Object}] a pin's metadata
        # @return [Set<Environment>, nil]
        sig { params(metadata: T::Hash[String, T.untyped]).returns(T.nilable(T::Set[Environment])) }
        def deserialize(metadata)
          block = metadata[METADATA_KEY]
          return nil unless block.is_a?(Hash)

          hosts = Array(block[HOST_KEY]).map { |os| Host.new(os: os.to_s.to_sym) }
          images = Array(block[IMAGE_KEY]).map { |name| Image.new(name: name.to_s) }
          Set.new(hosts + images)
        end
      end

      # How the manifest or a message names this environment.
      sig { abstract.returns(String) }
      def to_s; end

      # The host of one OS: `host :darwin do … end`.
      class Host
        extend T::Sig
        extend T::Helpers
        include Environment
        final!
        include Dev::ValueEquality::Derived

        # The OSes dev runs on as a host (Dev::Platform.os without windows,
        # where dev runs under WSL, a linux host).
        OSES = T.let(%i[darwin linux].freeze, T::Array[Symbol])

        # @return [Symbol] :darwin or :linux
        sig(:final) { returns(Symbol) }
        attr_reader :os

        # @param os [Symbol] the OS
        # @raise [UnknownHostError] for an OS dev never hosts on
        sig(:final) { params(os: Symbol).void }
        def initialize(os:)
          unless OSES.include?(os)
            raise UnknownHostError,
              "`host #{os.inspect}` names no host dev runs on — one of #{OSES.map(&:inspect).join(", ")}"
          end

          @os = os
          freeze
        end

        sig(:final) { override.returns(String) }
        def to_s
          "host #{@os.inspect}"
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [@os]
        end
      end

      # An image by name: `image "name", from: … do … end`.
      class Image
        extend T::Sig
        extend T::Helpers
        include Environment
        final!
        include Dev::ValueEquality::Derived

        # @return [String] the `image` block's name
        sig(:final) { returns(String) }
        attr_reader :name

        sig(:final) { params(name: String).void }
        def initialize(name:)
          @name = name
          freeze
        end

        sig(:final) { override.returns(String) }
        def to_s
          "image #{@name.inspect}"
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [@name]
        end
      end
    end
  end
end

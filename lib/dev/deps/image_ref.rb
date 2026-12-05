# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The coordinate of an image declaration: the tagged floor in a
    # container registry, `<host>/<repository>:<tag>`. The DSL parses it
    # once from the row's `from:`; OciRepository reads the parts to address
    # the registry and rebuilds it from a pin's `from` metadata and version.
    #
    # The tag is part of the coordinate: a tag names one artifact, so the
    # floor's universe is that artifact, and the lock's version is the tag.
    class ImageRef
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The written form is not `<registry>/<repository>:<tag>`.
      class FormatError < StandardError; end

      # `<host>/<repository>:<tag>` — the host has a dot or a port (so a bare
      # Hub name is refused: the floor is never a floating `ubuntu:22.04`),
      # the tag is a tag, never a digest.
      WRITTEN = %r{\A(?<host>[a-z0-9.-]+(?::\d+)?)/(?<repository>[a-z0-9._/-]+):(?<tag>[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})\z}

      # @return [String] the registry host, with its port when it has one
      sig { returns(String) }
      attr_reader :host

      # @return [String] the repository path within the registry
      sig { returns(String) }
      attr_reader :repository

      # @return [String] the tag resolved to a digest
      sig { returns(String) }
      attr_reader :tag

      # @param host [String] the registry host
      # @param repository [String] the repository path within it
      # @param tag [String] the tag
      sig { params(host: String, repository: String, tag: String).void }
      def initialize(host:, repository:, tag:)
        @host = host
        @repository = repository
        @tag = tag
        freeze
      end

      # @return [String] `<host>/<repository>`: the floor without its tag,
      #   what a pin records as `from`
      sig { returns(String) }
      def path
        "#{host}/#{repository}"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [host, repository, tag]
      end

      class << self
        extend T::Sig

        # @param written [String] `<host>/<repository>:<tag>` as an image row writes it
        # @return [ImageRef]
        # @raise [FormatError] if the string is not of that form
        sig { params(written: String).returns(ImageRef) }
        def parse(written)
          match = WRITTEN.match(written)
          unless match
            raise FormatError,
              "#{written.inspect} is not a floor reference — declare `from: \"<registry>/<repository>:<tag>\"` " \
                "(a registry host, a repository, a tag to resolve; dev locks the digest)"
          end

          new(host: T.must(match[:host]), repository: T.must(match[:repository]), tag: T.must(match[:tag]))
        end
      end
    end
  end
end

# typed: strict
# frozen_string_literal: true

require "json"
require "pathname"
require_relative "ficsit_peer"

module Dev
  module Deps
    # A plugin's `.uplugin` — Unreal's plugin descriptor, with the keys SML
    # adds. Its `Plugins` list is the plugins this one references: the
    # engine reads `Name` and `Enabled` to know what to load, SML reads a
    # `SemVersion` range on a reference as the versions of that mod the
    # plugin runs with, and SMR reads the references carrying one as the
    # version's dependencies. Held as the JSON document the file parses
    # to; `declaring` is the one edit dev makes — a reference per peer the
    # lock exports (FicsitPeer), an existing reference of the mod given
    # the lock's range, a missing one added enabled, every other key left
    # as the project wrote it — and `write` puts the result in a laid-out
    # copy. The staged plugin's own file is read, never written.
    class PluginDescriptor
      extend T::Sig

      # The file is not a JSON object, or its `Plugins` is not a list.
      class MalformedDescriptorError < RuntimeError; end

      PLUGINS_KEY = "Plugins"
      NAME_KEY = "Name"
      ENABLED_KEY = "Enabled"
      SEM_VERSION_KEY = "SemVersion"

      JsonHash = T.type_alias { T::Hash[String, T.untyped] }

      class << self
        extend T::Sig

        # The descriptor a `.uplugin` file holds.
        #
        # @param path [Pathname]
        # @return [PluginDescriptor]
        # @raise [MalformedDescriptorError]
        sig { params(path: Pathname).returns(PluginDescriptor) }
        def read(path)
          document = JSON.parse(path.read)
          raise MalformedDescriptorError, "expected a JSON object" unless document.is_a?(Hash)

          new(document:)
        rescue JSON::ParserError, MalformedDescriptorError => e
          raise MalformedDescriptorError, "#{path}: #{e.message}"
        end
      end

      # @return [Array<Hash>] the `Plugins` references, as written; none when the key is absent
      sig { returns(T::Array[JsonHash]) }
      attr_reader :references

      # @param document [Hash] the parsed `.uplugin`
      # @raise [MalformedDescriptorError] `Plugins` present and not a list
      sig { params(document: JsonHash).void }
      def initialize(document:)
        @document = document
        @references = T.let(references_of(document), T::Array[JsonHash])
        freeze
      end

      # The descriptor with each peer declared: a reference the plugin
      # already carries for the mod takes the lock's range, keeping its
      # other keys; a mod the plugin does not reference gets a new one,
      # enabled — the engine refuses a reference without `Enabled`.
      # References of plugins that are no peer are left alone.
      #
      # @param peers [Array<FicsitPeer>]
      # @return [PluginDescriptor] a new descriptor; this one is unchanged
      sig { params(peers: T::Array[FicsitPeer]).returns(PluginDescriptor) }
      def declaring(peers)
        declared = peers.reduce(@references) { |references, peer| declare(references, peer) }
        PluginDescriptor.new(document: @document.merge(PLUGINS_KEY => declared))
      end

      # Write the descriptor as a `.uplugin` file.
      #
      # @param path [Pathname]
      # @return [void]
      sig { params(path: Pathname).void }
      def write(path)
        path.write("#{JSON.pretty_generate(@document)}\n")
      end

      private

      # @param document [Hash]
      # @return [Array<Hash>]
      # @raise [MalformedDescriptorError]
      sig { params(document: JsonHash).returns(T::Array[JsonHash]) }
      def references_of(document)
        references = document.fetch(PLUGINS_KEY, [])
        raise MalformedDescriptorError, "#{PLUGINS_KEY}: expected a list" unless references.is_a?(Array)

        references.map do |reference|
          raise MalformedDescriptorError, "#{PLUGINS_KEY}: expected a list of objects, found #{reference.inspect}" unless reference.is_a?(Hash)

          reference
        end
      end

      # @param references [Array<Hash>]
      # @param peer [FicsitPeer]
      # @return [Array<Hash>] the references with the peer's declared
      sig { params(references: T::Array[JsonHash], peer: FicsitPeer).returns(T::Array[JsonHash]) }
      def declare(references, peer)
        range = { SEM_VERSION_KEY => peer.requirement.to_s }
        referenced = references.any? { |reference| reference[NAME_KEY] == peer.mod_reference }
        return references + [{ NAME_KEY => peer.mod_reference, ENABLED_KEY => true }.merge(range)] unless referenced

        references.map { |reference| reference[NAME_KEY] == peer.mod_reference ? reference.merge(range) : reference }
      end
    end
  end
end

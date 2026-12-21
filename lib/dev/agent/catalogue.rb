# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require_relative "../version"
require_relative "provider"

module Dev
  module Agent
    # The ACP agents dev knows: the shipped catalogue (share/agent-providers.yml)
    # under the deployment's and the user's custom entries (`agent.providers`
    # in a config.yml, Settings#agent_providers). A custom entry of a shipped
    # name replaces the shipped row — how an org pins a different argv or
    # install line for a well-known agent. Read once at construction; the
    # rows are coerced on fetch, so a malformed entry is refused when it is
    # asked for, naming itself.
    class Catalogue
      extend T::Sig

      # `agent.provider` names no entry of the catalogue.
      class UnknownProviderError < RuntimeError; end

      # The catalogue dev-core ships.
      SHIPPED_PATH = T.let(Pathname(Dev::Version::ROOT) / "share" / "agent-providers.yml", Pathname)

      # @param path [Pathname] the shipped catalogue (injectable for tests)
      # @param custom [Hash{String => Object}] the custom rows, by name
      sig { params(path: Pathname, custom: T::Hash[String, T.untyped]).void }
      def initialize(path: SHIPPED_PATH, custom: {})
        @rows = T.let(shipped_rows(path).merge(custom), T::Hash[String, T.untyped])
      end

      # The names the catalogue answers to, shipped first.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def names
        @rows.keys
      end

      # @param name [String] a catalogue key
      # @return [Provider]
      # @raise [UnknownProviderError] when no row has the name
      # @raise [Provider::MalformedProviderError] when the row is not a provider
      sig { params(name: String).returns(Provider) }
      def fetch(name)
        unless @rows.key?(name)
          raise UnknownProviderError,
            "agent provider '#{name}' is not in the catalogue (#{names.join(", ")}) — set `agent.provider` to one of them, " \
              "or declare it under `agent.providers.#{name}` in your config.yml"
        end

        Provider.parse(name, @rows.fetch(name))
      end

      private

      # @param path [Pathname]
      # @return [Hash{String => Object}] the shipped rows; none when the file is absent
      sig { params(path: Pathname).returns(T::Hash[String, T.untyped]) }
      def shipped_rows(path)
        return {} unless path.file?

        loaded = YAML.safe_load(path.read) || {}
        loaded.is_a?(Hash) ? loaded.transform_keys(&:to_s) : {}
      end
    end
  end
end

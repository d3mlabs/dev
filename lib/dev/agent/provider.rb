# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Agent
    # One ACP agent dev can drive, as the catalogue states it
    # (share/agent-providers.yml, or a custom `agent.providers` entry of the
    # same schema): the argv that starts it as an ACP server over stdio, the
    # environment variable carrying its API key, the one line that installs
    # it, the model it is set to when nothing else names one, and the ACP
    # methods beyond the core it answers (#extensions). Nothing here is a
    # vendor's: the catalogue names them, dev reads the row.
    class Provider
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A catalogue row that is not one: no command, a command that is not
      # a list of words, a key of the wrong shape.
      class MalformedProviderError < RuntimeError; end

      # The capability the `extensions:` map spells for selecting a model
      # per session (ACP's `session/set_model`, unstable in the spec and
      # therefore per agent).
      SET_MODEL = "set_model"

      # The catalogue's keys.
      COMMAND_KEY = "command"
      AUTH_KEY = "auth"
      AUTH_ENV_KEY = "env"
      INSTALL_KEY = "install"
      DEFAULT_MODEL_KEY = "default_model"
      EXTENSIONS_KEY = "extensions"

      # The catalogue key the entry is known by — the name `agent.provider` spells.
      sig { returns(String) }
      attr_reader :name

      # The argv that starts the agent as an ACP server over stdio.
      sig { returns(T::Array[String]) }
      attr_reader :command

      # The environment variable carrying the API key; nil when the CLI
      # keeps its own login and dev reads nothing.
      sig { returns(T.nilable(String)) }
      attr_reader :auth_env

      # The one line that installs the command on a host.
      sig { returns(String) }
      attr_reader :install

      # The model a session is set to when nothing else names one; nil
      # rides the agent's own default.
      sig { returns(T.nilable(String)) }
      attr_reader :default_model

      # ACP methods beyond the core, by the capability dev asks for.
      sig { returns(T::Hash[String, String]) }
      attr_reader :extensions

      # @param name [String]
      # @param command [Array<String>]
      # @param auth_env [String, nil]
      # @param install [String]
      # @param default_model [String, nil]
      # @param extensions [Hash{String => String}]
      sig do
        params(
          name: String, command: T::Array[String], install: String, auth_env: T.nilable(String),
          default_model: T.nilable(String), extensions: T::Hash[String, String],
        ).void
      end
      def initialize(name:, command:, install:, auth_env: nil, default_model: nil, extensions: {})
        @name = name
        @command = command
        @install = install
        @auth_env = auth_env
        @default_model = default_model
        @extensions = extensions
      end

      class << self
        extend T::Sig

        # A provider from its catalogue row, coerced at the boundary.
        #
        # @param name [String] the catalogue key
        # @param raw [Object] the row as YAML delivered it
        # @return [Provider]
        # @raise [MalformedProviderError] when the row is not a provider
        sig { params(name: String, raw: T.untyped).returns(Provider) }
        def parse(name, raw)
          raise MalformedProviderError, "agent provider '#{name}' is not a mapping" unless raw.is_a?(Hash)

          new(
            name: name,
            command: parse_command(name, raw[COMMAND_KEY]),
            install: parse_install(name, raw[INSTALL_KEY]),
            auth_env: parse_auth_env(name, raw[AUTH_KEY]),
            default_model: optional_string(name, DEFAULT_MODEL_KEY, raw[DEFAULT_MODEL_KEY]),
            extensions: parse_extensions(name, raw[EXTENSIONS_KEY]),
          )
        end

        private

        # @param name [String]
        # @param raw [Object]
        # @return [Array<String>] a non-empty list of words
        # @raise [MalformedProviderError]
        sig { params(name: String, raw: T.untyped).returns(T::Array[String]) }
        def parse_command(name, raw)
          words = raw.is_a?(Array) ? raw : []
          unless words.any? && words.all? { |word| word.is_a?(String) && !word.empty? }
            raise MalformedProviderError,
              "agent provider '#{name}' needs `#{COMMAND_KEY}: [<executable>, <arg>…]` — the argv that starts it as an ACP server"
          end

          words.map(&:to_s)
        end

        # @param name [String]
        # @param raw [Object]
        # @return [String]
        # @raise [MalformedProviderError]
        sig { params(name: String, raw: T.untyped).returns(String) }
        def parse_install(name, raw)
          return raw if raw.is_a?(String) && !raw.strip.empty?

          raise MalformedProviderError,
            "agent provider '#{name}' needs `#{INSTALL_KEY}: <one line>` — what installs its command on a host"
        end

        # @param name [String]
        # @param raw [Object] the `auth:` mapping
        # @return [String, nil]
        # @raise [MalformedProviderError]
        sig { params(name: String, raw: T.untyped).returns(T.nilable(String)) }
        def parse_auth_env(name, raw)
          return nil if raw.nil?
          raise MalformedProviderError, "agent provider '#{name}': `#{AUTH_KEY}:` is a mapping (`#{AUTH_ENV_KEY}: <VAR>`)" unless raw.is_a?(Hash)

          optional_string(name, "#{AUTH_KEY}.#{AUTH_ENV_KEY}", raw[AUTH_ENV_KEY])
        end

        # @param name [String]
        # @param raw [Object] the `extensions:` mapping
        # @return [Hash{String => String}]
        # @raise [MalformedProviderError]
        sig { params(name: String, raw: T.untyped).returns(T::Hash[String, String]) }
        def parse_extensions(name, raw)
          return {} if raw.nil?
          raise MalformedProviderError, "agent provider '#{name}': `#{EXTENSIONS_KEY}:` is a mapping of capability → method" unless raw.is_a?(Hash)

          raw.to_h do |capability, method|
            unless method.is_a?(String) && !method.empty?
              raise MalformedProviderError, "agent provider '#{name}': extension '#{capability}' names no method"
            end

            [capability.to_s, method]
          end
        end

        # @param name [String]
        # @param key [String] the key, for the message
        # @param raw [Object]
        # @return [String, nil] nil for null or blank
        # @raise [MalformedProviderError] for a non-string
        sig { params(name: String, key: String, raw: T.untyped).returns(T.nilable(String)) }
        def optional_string(name, key, raw)
          return nil if raw.nil?
          raise MalformedProviderError, "agent provider '#{name}': `#{key}:` is a string" unless raw.is_a?(String)

          raw.strip.empty? ? nil : raw
        end
      end

      # The executable the spawn resolves on PATH: the command's first word.
      #
      # @return [String]
      sig { returns(String) }
      def executable
        T.must(@command.first)
      end

      # The ACP method that selects a model per session, when the agent
      # answers one.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      def set_model_method
        @extensions[SET_MODEL]
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@name, @command, @auth_env, @install, @default_model, @extensions]
      end
    end
  end
end

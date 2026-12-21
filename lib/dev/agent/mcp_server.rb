# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Agent
    # One MCP server a project lets its agent passes reach (`agent: mcp:
    # allow:` in dev.yml, ProjectPolicy): the server's name, the argv that
    # starts it, and the environment variables it is handed — by *name*,
    # read from the process environment when the session opens, so a
    # committed dev.yml carries no value. Rendered as ACP's `mcpServers`
    # entry on `session/new` (#to_acp); no agent subcommand ever converges it.
    class McpServer
      extend T::Sig
      include Dev::ValueEquality::Derived

      # An allow entry that is not a server: no name, no command, an env
      # entry that is not a variable name.
      class MalformedServerError < RuntimeError; end

      NAME_KEY = "name"
      COMMAND_KEY = "command"
      ARGS_KEY = "args"
      ENV_KEY = "env"

      sig { returns(String) }
      attr_reader :name

      sig { returns(String) }
      attr_reader :command

      sig { returns(T::Array[String]) }
      attr_reader :args

      # The variables passed through, by name.
      sig { returns(T::Array[String]) }
      attr_reader :env

      # @param name [String]
      # @param command [String]
      # @param args [Array<String>]
      # @param env [Array<String>] variable names
      sig { params(name: String, command: String, args: T::Array[String], env: T::Array[String]).void }
      def initialize(name:, command:, args: [], env: [])
        @name = name
        @command = command
        @args = args
        @env = env
      end

      class << self
        extend T::Sig

        # @param raw [Object] one `allow:` entry as YAML delivered it
        # @return [McpServer]
        # @raise [MalformedServerError]
        sig { params(raw: T.untyped).returns(McpServer) }
        def parse(raw)
          unless raw.is_a?(Hash)
            raise MalformedServerError,
              "an `agent: mcp: allow:` entry is a mapping (`#{NAME_KEY}:`, `#{COMMAND_KEY}:`, optional `#{ARGS_KEY}:`, `#{ENV_KEY}:`)"
          end

          name = word(raw[NAME_KEY]) || raise(MalformedServerError, "an `agent: mcp: allow:` entry needs `#{NAME_KEY}:`")
          command = word(raw[COMMAND_KEY]) ||
            raise(MalformedServerError, "MCP server '#{name}' needs `#{COMMAND_KEY}:` — the executable that starts it")
          new(name: name, command: command, args: words(name, ARGS_KEY, raw[ARGS_KEY]), env: words(name, ENV_KEY, raw[ENV_KEY]))
        end

        private

        # @param raw [Object]
        # @return [String, nil] a non-blank string
        sig { params(raw: T.untyped).returns(T.nilable(String)) }
        def word(raw)
          raw.is_a?(String) && !raw.strip.empty? ? raw : nil
        end

        # @param name [String] the server, for the message
        # @param key [String] the list's key, for the message
        # @param raw [Object]
        # @return [Array<String>] empty for nil
        # @raise [MalformedServerError] for anything but a list of words
        sig { params(name: String, key: String, raw: T.untyped).returns(T::Array[String]) }
        def words(name, key, raw)
          return [] if raw.nil?
          return raw if raw.is_a?(Array) && raw.all? { |entry| word(entry) }

          raise MalformedServerError, "MCP server '#{name}': `#{key}:` is a list of words"
        end
      end

      # ACP's `mcpServers` entry, the environment read now.
      #
      # @param environment [Hash{String => String}] the process environment
      # @return [Hash]
      sig { params(environment: T::Hash[String, T.nilable(String)]).returns(T::Hash[String, T.untyped]) }
      def to_acp(environment)
        {
          "name" => @name,
          "command" => @command,
          "args" => @args,
          "env" => @env.filter_map { |variable| environment[variable] && { "name" => variable, "value" => environment[variable] } },
        }
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@name, @command, @args, @env]
      end
    end
  end
end
